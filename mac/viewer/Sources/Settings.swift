// 설정: the bot's config file as a form, one section at a time. Saves go through the bot's own save tool (app-save.ts or slackme-save)
// (validated with the bot's zod schema, written atomically, previous version kept in state/edits/). Changes that widen
// what the bot does under the owner's name, run programs, feed private material to the answering model or cost more are
// listed for a confirm first; paths the form does not know (mcpServers …) the save tool names, and sendConfig asks. A
// saved config applies at the bot's next start: the app restarts it as soon as nothing is in flight.

import AppKit
import SwiftUI

/// Why a change needs a second look (shown in the confirm, grouped).
enum Risk: String {
  case identity = "봇이 누구로 말하는지"
  case asOwner = "내 이름으로 답하거나 승인하는 범위"
  case runsCode = "실행하는 프로그램과 접속하는 곳"
  case privateData = "답변 모델이 읽게 되는 내 자료"
  case cost = "모델 비용"
}

struct Field: Identifiable {
  enum Kind {
    case text
    case int(String)
    case bool
    case choice([String])
    /// A fixed set of values shown by name: (value, label).
    case options([(String, String)])
    /// [String], one per line.
    case list
    /// {String: String}, "key 값" per line.
    case map
  }
  let path: [String]
  let label: String
  let kind: Kind
  var help = ""
  var risk: Risk? = nil
  /// Text that may be left empty: empty removes the key.
  var optional = false
  /// What the bot uses while the key is absent (shown, and setting it is no change).
  var fallback: Any? = nil
  /// Only this change (old, new; absent → fallback) needs the confirm, e.g. switching to live.
  var riskIf: ((Any?, Any?) -> Bool)? = nil
  var id: String { path.joined(separator: ".") }

  /// A value as the confirm shows it: an option's name, else shortValue.
  func show(_ v: Any?) -> String {
    if id == "rex.hosts" { return RexRules.summary(v) }  // Rex.swift
    if case .options(let o) = kind, let s = v as? String, let label = o.first(where: { $0.0 == s })?.1 { return label }
    return shortValue(v)
  }
}

struct SettingsSection: Identifiable {
  let id: String
  let title: String
  let icon: String
  let about: String
  let fields: [Field]
}

private let models = ["opus", "sonnet", "haiku"]
private let efforts = ["low", "medium", "high", "xhigh", "max"]
/// review.codeReviewLevel (ConfigSchema): no "max".
private let reviewLevels = ["low", "medium", "high", "xhigh"]

/// The outcome of the app's own check before a config save: the field paths the owner saw and accepted.
enum ConfirmResult { case cancel, proceed([String]) }

/// Paths the save script still wants confirmed (it is stricter in places, e.g. lowering a cap): shown old → new from
/// the SAME request that will be resent.
@MainActor
func confirmScriptPaths(_ paths: [String], old: Any?, new: Any?) -> Bool {
  let fields = settingsSections.flatMap(\.fields)
  var seen = Set<String>()
  let lines: [String] = paths.compactMap { p in
    let f = fields.first { $0.id == p || p.hasPrefix($0.id + ".") }
    let key = f?.id ?? p
    guard seen.insert(key).inserted else { return nil }
    let at = key.split(separator: ".").map(String.init)
    return "• \(f?.label ?? p): \(shortValue(jsonGet(old, at))) → \(shortValue(jsonGet(new, at)))"
  }
  NSApp.activate(ignoringOtherApps: true)
  let a = NSAlert()
  a.messageText = "확인이 필요한 설정이에요"
  a.informativeText = lines.joined(separator: "\n") + "\n\n저장할까요? 이전 설정은 state/edits/에 남아요."
  a.addButton(withTitle: "저장")
  a.addButton(withTitle: "취소")
  return a.runModal() == .alertFirstButtonReturn
}

/// Sends ONE config request. While the script names changed paths the owner has not seen, shows them and resends the
/// SAME request with them added — never rebuilt from the live form or editor, so nothing typed meanwhile rides along,
/// and confirmedPaths only ever lists what the owner was shown.
@MainActor
func sendConfig(_ op: [String: Any], confirmed: [String], old: Any?, new: Any?, _ done: @escaping @MainActor ([String: Any]) -> Void) {
  var req = op
  req["confirmedPaths"] = confirmed
  BotScript.run(req) { reply in
    guard let paths = reply["needsConfirm"] as? [String], !paths.isEmpty else { return done(reply) }
    let fresh = paths.filter { p in !confirmed.contains { p == $0 || p.hasPrefix($0 + ".") } }
    guard !fresh.isEmpty else { return done(["ok": false, "error": "확인 처리 오류 · 저장 안 함"]) }
    guard confirmScriptPaths(fresh, old: old, new: new) else { return done(["ok": false, "cancelled": true]) }
    sendConfig(op, confirmed: confirmed + fresh, old: old, new: new, done)
  }
}

/// Sets a nested value in a JSON dictionary (creating objects on the way).
func setJSON(_ root: inout [String: Any], _ path: [String], _ v: Any) {
  guard let k = path.first else { return }
  if path.count == 1 { return root[k] = v }
  var child = root[k] as? [String: Any] ?? [:]
  setJSON(&child, Array(path.dropFirst()), v)
  root[k] = child
}

let settingsSections: [SettingsSection] = builtInSections

private let builtInSections: [SettingsSection] = [
  SettingsSection(id: "principal", title: "나", icon: "person", about: "봇이 누구로 말하는지", fields: [
    Field(path: ["principal", "name"], label: "이름", kind: .text, help: "봇이 이 이름으로 답해요", risk: .identity),
    Field(path: ["principal", "role"], label: "역할 한 줄", kind: .text, help: "비워 두면 쓰지 않아요", risk: .identity, optional: true),
    Field(path: ["principal", "pronoun"], label: "호칭", kind: .options([("he", "그"), ("she", "그녀"), ("they", "they")]), risk: .identity),
  ]),
  SettingsSection(id: "trigger", title: "감시", icon: "eye", about: "어느 대화에 내 이름으로 답할지", fields: [
    Field(
      path: ["trigger", "postMode"], label: "보내기", kind: .options([("shadow", "연습"), ("live", "실제로 보내기")]),
      help: "연습: 답을 쓰기만 하고 Slack에 보내지 않아요", risk: .asOwner, fallback: "live", riskIf: { _, new in (new as? String) == "live" }),
    Field(
      path: ["trigger", "markPosts"], label: "봇 표시", kind: .bool, help: "보내는 답 앞에 로봇 표시를 붙여 봇이 쓴 걸 알려요", risk: .asOwner,
      fallback: false, riskIf: { _, new in (new as? Bool) == false }),
    Field(path: ["trigger", "maxRepliesPerThread"], label: "스레드당 답 한도", kind: .int("개"), help: "0이면 제한 없음", fallback: 0),
    Field(path: ["trigger", "dms"], label: "1:1 DM에 답하기", kind: .bool, risk: .asOwner),
    Field(path: ["trigger", "posterModel"], label: "게시 모델", kind: .choice(models), help: "답을 Slack에 올리는 단계", risk: .cost),
  ]),
  channelSettingsSection,  // Channels.swift: 답하는 채널, 질문 채널, 결정 채널, 채널 이름 as one list of channels
  SettingsSection(id: "answer", title: "답변", icon: "text.bubble", about: "답을 만드는 모델과 한도", fields: [
    Field(path: ["answer", "model"], label: "깊게 답할 때", kind: .choice(models), risk: .cost),
    Field(path: ["answer", "deepEffort"], label: "깊게 · 생각 수준", kind: .choice(efforts), risk: .cost),
    Field(path: ["answer", "quickModel"], label: "빠르게 답할 때", kind: .choice(models), risk: .cost),
    Field(path: ["answer", "quickEffort"], label: "빠르게 · 생각 수준", kind: .choice(efforts), risk: .cost),
    Field(path: ["answer", "routerModel"], label: "빠르게/깊게 고르는 모델", kind: .choice(models), risk: .cost),
    Field(path: ["answer", "timeoutSec"], label: "답변 제한 시간", kind: .int("초")),
    Field(path: ["answer", "maxConcurrent"], label: "동시에 만드는 답", kind: .int("개")),
    Field(path: ["answer", "threadMessages"], label: "읽는 스레드 메시지", kind: .int("개")),
  ]),
  SettingsSection(id: "poll", title: "확인 간격", icon: "clock", about: "Slack을 얼마나 자주 보는지", fields: [
    Field(
      path: ["watcher", "enabled"], label: "즉시 깨우기", kind: .bool,
      help: "Slack 알림이 뜨면 바로 확인해요 · 감시 앱에 전체 디스크 접근 권한이 필요해요", fallback: true),
    Field(path: ["poll", "daySec"], label: "낮 간격", kind: .int("초")),
    Field(path: ["poll", "dayMaxSec"], label: "낮 최대 간격", kind: .int("초"), help: "조용할 때 늘어나는 한도"),
    Field(path: ["poll", "nightSec"], label: "밤 간격", kind: .int("초")),
    Field(path: ["poll", "dayStartHour"], label: "낮 시작", kind: .int("시")),
    Field(path: ["poll", "dayEndHour"], label: "낮 끝", kind: .int("시")),
  ]),
  SettingsSection(id: "knowledge", title: "팀 지식", icon: "books.vertical", about: "봇이 답할 때 읽는 자료를 어디서 모으는지 · 결정을 모으는 채널은 채널에서 골라요", fields: [
    Field(path: ["knowledge", "intervalSec"], label: "정리 간격", kind: .int("초")),
    Field(path: ["knowledge", "model"], label: "정리 모델", kind: .choice(models), risk: .cost),
    Field(path: ["knowledge", "maxDecisionsKb"], label: "팀 결정 문서 한도", kind: .int("KB"), help: "넘으면 오래된 내용을 보관함으로 옮겨요"),
    Field(path: ["knowledge", "teamAuthors"], label: "팀원", kind: .list, help: "결정으로 인정하는 사람의 Slack ID", risk: .privateData),
    Field(path: ["knowledge", "ownerNotesDirs"], label: "내 메모 폴더", kind: .list, risk: .privateData),
    Field(path: ["knowledge", "ownerProfileFiles"], label: "내 프로필 파일", kind: .list, risk: .privateData),
    Field(path: ["knowledge", "chatDecisions", "projects"], label: "결정을 찾는 Claude 프로젝트", kind: .list, risk: .privateData),
    Field(path: ["knowledge", "chatDecisions", "intervalMin"], label: "대화 결정 확인 간격", kind: .int("분")),
    Field(path: ["knowledge", "chatDecisions", "model"], label: "대화 결정 모델", kind: .choice(models), risk: .cost),
    Field(path: ["repoRefreshIntervalSec"], label: "레포 갱신 간격", kind: .int("초")),
    Field(path: ["repoMaxAgeSec"], label: "레포 최대 나이", kind: .int("초")),
  ]),
  // The Swift bot's session records (plan §11.G). Fallbacks mirror SlackMeKit's SessionMemoryDefaults (the app is built
  // apart from the bot's Swift package). The whole block is risky for the save tool (·비공개 자료·), so every field asks.
  SettingsSection(id: "sessions", title: "작업 기록", icon: "clock.arrow.circlepath", about: "내 Claude Code 작업 세션에서 결정·결과·과정을 기록해요 (Swift 봇)", fields: [
    Field(path: ["sessionMemory", "enabled"], label: "작업 기록", kind: .bool, help: "끝났거나 한동안 쉰 세션을 정리해 기록해요", risk: .privateData, fallback: false),
    Field(path: ["knowledge", "chatDecisions", "projects"], label: "기록하는 프로젝트", kind: .list, help: "이 폴더 아래의 세션만 (팀 지식의 같은 목록)", risk: .privateData),
    Field(path: ["sessionMemory", "record", "decisions"], label: "결정 기록", kind: .bool, risk: .privateData, fallback: true),
    Field(path: ["sessionMemory", "record", "results"], label: "결과 기록", kind: .bool, risk: .privateData, fallback: true),
    Field(path: ["sessionMemory", "record", "process"], label: "과정 기록", kind: .bool, risk: .privateData, fallback: true),
    Field(
      path: ["sessionMemory", "audience"], label: "누가 읽나", kind: .options([("answer", "답변에도 씀"), ("owner", "나만 봄")]),
      help: "답변에도 씀: 봇의 답변 자료에 두어 답할 때 읽어요 · 나만 봄: 앱에서만", risk: .privateData, fallback: "answer"),
    Field(path: ["sessionMemory", "model"], label: "정리 모델", kind: .choice(models), risk: .cost, fallback: "sonnet"),
    Field(path: ["sessionMemory", "maxChunksPerRun"], label: "한 번에 정리하는 조각", kind: .int("개"), risk: .cost, fallback: 4),
    Field(path: ["sessionMemory", "idleMin"], label: "쉬는 세션으로 볼 시간", kind: .int("분"), risk: .privateData, fallback: 30),
    Field(path: ["sessionMemory", "intervalMin"], label: "확인 간격", kind: .int("분"), risk: .privateData, fallback: 30),
    Field(path: ["sessionMemory", "keepSessions"], label: "목록에 남기는 세션", kind: .int("개"), risk: .privateData, fallback: 200),
    Field(path: ["sessionMemory", "keepDays"], label: "보관 기간", kind: .int("일"), risk: .privateData, fallback: 180),
    Field(
      path: ["sessionMemory", "retention"], label: "기간이 지나면", kind: .options([("archive", "보관함으로"), ("delete", "지우기")]), risk: .privateData,
      fallback: "archive"),
  ]),
  // 지식 폴더 (private/knowledge-hub/PLAN.md §3.1). Fallbacks mirror SlackMeKit's HubDefaults; the whole block is risky for
  // the save tool (·비공개 자료·), so every field asks. The location is also checked by the save tool (HubLayout.check).
  SettingsSection(id: "hub", title: "지식 폴더", icon: "folder", about: "프로젝트마다 결정·작업 기록·설계 문서·회의록 요약·이어가기 메모를 한 폴더에 모아 Claude Code 작업에 참고해요. 직접 넣은 파일은 코드 작업에서만 써요 · Slack 답변에는 봇이 정리한 것만 들어가요 (Swift 봇)", fields: [
    Field(path: ["hub", "enabled"], label: "지식 폴더", kind: .bool, help: "켜면 봇이 정리 간격마다 폴더를 새로 정리해요", risk: .privateData, fallback: false),
    Field(path: ["hub", "dir"], label: "위치", kind: .text, help: "봇 데이터 폴더와 작업 프로젝트 밖의 실제 폴더 · 없으면 봇이 만들어요", risk: .privateData, fallback: Hub.defaultDir),
    Field(path: ["hub", "collect", "memory"], label: "Claude 프로젝트 메모", kind: .bool, help: "~/.claude/projects/…/memory의 프로젝트 메모", risk: .privateData, fallback: true),
    Field(path: ["hub", "collect", "dualBrain"], label: "dual-brain 메모", kind: .bool, help: "프로젝트의 .dual-brain/MEMORY.md", risk: .privateData, fallback: true),
    Field(path: ["hub", "collect", "plans"], label: "계획 문서", kind: .bool, help: ".omc · .omx의 plans · 결정이 아닐 수 있다고 표시해요", risk: .privateData, fallback: true),
    Field(path: ["hub", "collect", "notes"], label: "노트", kind: .bool, help: ".omc · .omx의 notepad와 project-memory", risk: .privateData, fallback: true),
    Field(path: ["hub", "collect", "recaps"], label: "압축 요약", kind: .bool, help: "Claude Code가 대화를 압축할 때 남긴 요약을 작업 기록에 넣어요", risk: .privateData, fallback: true),
    Field(path: ["hub", "intervalMin"], label: "정리 간격", kind: .int("분"), risk: .privateData, fallback: 30),
    Field(path: ["hub", "docsModel"], label: "자료 요약 모델", kind: .choice(models), risk: .cost, fallback: "sonnet"),
    Field(path: ["hub", "maxDocsPerRun"], label: "한 번에 요약하는 자료", kind: .int("개"), risk: .cost, fallback: 3),
  ]),
  SettingsSection(id: "review", title: "PR 리뷰", icon: "checklist", about: "요청받은 PR 리뷰와 GitHub 게시", fields: [
    Field(path: ["review", "enabled"], label: "리뷰 받기", kind: .bool, risk: .asOwner),
    Field(path: ["review", "autoApprove"], label: "문제 없으면 자동 승인", kind: .bool, help: "내 GitHub 계정으로 APPROVE", risk: .asOwner),
    Field(path: ["review", "ownerAutoPost"], label: "내 요청은 코멘트 자동 게시", kind: .bool, help: "✅ 없이 내 계정으로 코멘트", risk: .asOwner),
    Field(path: ["review", "repos"], label: "리뷰하는 레포", kind: .list, risk: .runsCode),
    Field(path: ["review", "claudeModel"], label: "검증 모델", kind: .choice(models), risk: .cost),
    Field(path: ["review", "codeReviewLevel"], label: "코드 리뷰 수준", kind: .choice(reviewLevels), risk: .cost),
    Field(path: ["review", "agyModel"], label: "Gemini 모델", kind: .text, risk: .cost, fallback: "gemini-4-neon-xhigh"),
    Field(path: ["review", "agyFullCheckout"], label: "Gemini에 전체 코드 보여주기", kind: .bool, help: "끄면 PR 정보와 diff만", risk: .privateData),
    Field(path: ["review", "agyBin"], label: "agy 실행 파일", kind: .text, risk: .runsCode, fallback: "agy"),
    Field(path: ["review", "timeoutMin"], label: "리뷰 제한 시간", kind: .int("분")),
    Field(path: ["review", "maxDiffKb"], label: "diff 한도", kind: .int("KB")),
    Field(path: ["review", "maxQueue"], label: "대기열 한도", kind: .int("개")),
    Field(path: ["review", "approvalTtlHours"], label: "✅ 기다리는 시간", kind: .int("시간")),
  ]),
  rexSettingsSection,  // Rex.swift
  toolSettingsSection,  // ToolsViews.swift: tool packages (MCP servers) as cards and an add sheet, no fields
]

/// Every field once (a path shown in two sections, like the session projects, is one setting).
private let allFields: [Field] = settingsSections.flatMap(\.fields).reduce(into: [Field]()) { acc, f in
  if !acc.contains(where: { $0.id == f.id }) { acc.append(f) }
}

// MARK: - JSON helpers

func jsonGet(_ root: Any?, _ path: [String]) -> Any? {
  path.reduce(root) { ($0 as? [String: Any])?[$1] }
}

func isJSONBool(_ v: Any?) -> Bool { (v as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false }

/// A stable text form for comparing two JSON values.
func canonical(_ v: Any?) -> String {
  guard let v, !(v is NSNull) else { return "null" }
  return (try? JSONSerialization.data(withJSONObject: [v], options: [.sortedKeys, .fragmentsAllowed]))
    .map { String(decoding: $0, as: UTF8.self) } ?? "\(v)"
}

/// Every leaf (and every array, as one value) by dotted path.
func flatten(_ v: Any?, _ prefix: [String] = []) -> [String: Any] {
  if let d = v as? [String: Any] {
    return d.reduce(into: [:]) { acc, kv in acc.merge(flatten(kv.value, prefix + [kv.key])) { a, _ in a } }
  }
  return [prefix.joined(separator: "."): v ?? NSNull()]
}

/// "3개", "켬", the value itself — short, for the confirm.
func shortValue(_ v: Any?) -> String {
  if isJSONBool(v) { return (v as? Bool) == true ? "켬" : "끔" }
  if let a = v as? [Any] { return "\(a.count)개" }
  if let d = v as? [String: Any] { return "\(d.count)개" }
  if v == nil || v is NSNull { return "없음" }
  return "\(v!)"
}

// MARK: - Model

@MainActor
final class SettingsModel: ObservableObject {
  @Published var section = settingsSections[0].id
  @Published private(set) var original: [String: Any] = [:]
  /// field id → new value, only for fields that differ from the file.
  @Published private(set) var edits: [String: Any] = [:]
  @Published private(set) var sha = ""
  @Published private(set) var loadError: String?
  @Published private(set) var saving = false
  @Published private(set) var note: (String, Level)?
  /// When the last save went through (the header turns it into 적용 대기 / 적용됨 against the bot's start time).
  @Published private(set) var savedAt: Date?
  /// Bumped when the values change from outside the fields (reload, revert): the fields then take the new value. While
  /// typing they keep their own draft, so the 3 s refresh never moves the cursor.
  @Published private(set) var generation = 0
  var onSaved: (() -> Void)?
  /// 나 › Claude 연결: whether the data root's .env has a token (nil: not looked yet). Never the token itself.
  @Published private(set) var tokenSet: Bool?
  @Published private(set) var tokenSaving = false
  @Published private(set) var tokenNote: (String, Level)?
  /// After a token save went through: restart the bot when idle, as a config save does.
  var onTokenSaved: (() -> Void)?
  /// 작업 기록 › the Claude Code hook, as slackme-save's claude-hooks status reads it (nil: not looked yet).
  @Published var hooks: HooksStatus?
  @Published var hooksBusy = false
  @Published var hooksNote: (String, Level)?
  /// 작업 기록 › the AGENTS.md pointer offer's outcome.
  @Published var pointerNote: (String, Level)?
  /// 지식 폴더 › the AGENTS.md line offer's outcome.
  @Published var hubPointerNote: (String, Level)?
  /// 처음 설정 다시 보기 (the dashboard opens the first-run guide).
  var onTutorial: (() -> Void)?
  /// 채널's rows and name lookups (Channels.swift): kept here, so a section switch never loses a lookup.
  let channels = ChannelSettings()
  /// 도구's packages, sheet and runs (Tools.swift): kept here for the same reason. Its init runs nothing.
  let tools = ToolsModel()

  init() { reload() }

  /// A field by its dotted path (one setting, even when two sections show it).
  func field(_ id: String) -> Field? { allFields.first { $0.id == id } }

  /// A value set from outside its field (a folder picked in a panel): the fields take the new values.
  func setFromOutside(_ f: Field, _ v: Any) {
    set(f, v)
    generation += 1
    channels.sync(self)
  }

  func refreshToken() { tokenSet = claudeTokenSet(AppPaths.dataRoot + "/.env") }

  /// Why setup's token step failed (already scrubbed), shown on the row it sends the owner to.
  func noteToken(_ why: String) { tokenNote = (why, .bad) }

  /// The token → .env through app-save "secret", the same request the setup page sends. The caller has already cleared
  /// its field: the value lives only in this call and the request, and an error shown is scrubbed of it.
  func saveToken(_ raw: String) {
    let value = raw.filter { !$0.isWhitespace }
    guard !value.isEmpty, !tokenSaving else { return }
    tokenSaving = true
    tokenNote = nil
    BotScript.run(["kind": "secret", "key": SetupModel.tokenKey(value), "value": value]) { [weak self] reply in
      guard let self else { return }
      self.tokenSaving = false
      self.refreshToken()
      if reply["ok"] as? Bool == true {
        self.tokenNote = ("저장했어요 · 봇을 다시 시작하면 적용돼요", .ok)
        self.onTokenSaved?()
      } else {
        self.tokenNote = (scrubToken(reply["error"] as? String ?? "저장하지 못했어요", value), .bad)
      }
    }
  }

  /// `new` is NSNull for a key to remove (an emptied optional field).
  var changes: [(field: Field, old: Any?, new: Any)] {
    allFields.compactMap { f in edits[f.id].map { (f, jsonGet(original, f.path) ?? f.fallback, $0) } }
  }
  func changed(_ f: Field) -> Bool { edits[f.id] != nil }
  func changedCount(_ s: SettingsSection) -> Int { s.fields.filter(changed).count }

  func reload() {
    let path = DocFile.find("config").path
    guard let data = FileManager.default.contents(atPath: path),
      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else {
      loadError = "설정 파일을 읽지 못했어요"
      return
    }
    original = obj
    sha = sha256Hex(data)
    loadError = nil
    edits = edits.filter { id, v in
      canonical(v) != canonical(jsonGet(obj, id.split(separator: ".").map(String.init)) ?? allFields.first { $0.id == id }?.fallback)
    }
    generation += 1
    channels.sync(self)
  }

  /// What the field shows: the edit, else the file's value, else what the bot uses while the key is absent.
  func value(_ f: Field) -> Any? {
    if let e = edits[f.id] { return e is NSNull ? nil : e }
    return jsonGet(original, f.path) ?? f.fallback
  }

  func set(_ f: Field, _ v: Any) {
    let v: Any = f.optional && (v as? String)?.trimmingCharacters(in: .whitespaces).isEmpty == true ? NSNull() : v
    edits[f.id] = canonical(v) == canonical(jsonGet(original, f.path) ?? f.fallback) ? nil : v
    note = nil
  }

  func revert() {
    edits = [:]
    note = nil
    generation += 1
    channels.sync(self)
  }

  func markSaved() { savedAt = Date() }

  func save() {
    let list = changes
    guard !list.isEmpty, !saving else { return }
    if let bad = list.first(where: { invalid($0.field, $0.new) != nil }) {
      note = ("\(bad.field.label): \(invalid(bad.field, bad.new)!)", .bad)
      section = settingsSections.first { $0.fields.contains { $0.id == bad.field.id } }?.id ?? section
      return
    }
    let risky = list.filter { isRisky($0.field, old: $0.old, new: $0.new) }
    if !risky.isEmpty && !confirmRisky(risky.map(confirmLine)) { return }
    saving = true
    // Frozen here: what the owner confirmed is exactly what is sent (and resent).
    var after = original
    for c in list { setJSON(&after, c.field.path, c.new) }
    let changes: [[String: Any]] = list.map { $0.new is NSNull ? ["path": $0.field.path, "delete": true] : ["path": $0.field.path, "value": $0.new] }
    let op: [String: Any] = ["kind": "config", "mode": "patch", "baseSha": sha, "changes": changes]
    sendConfig(op, confirmed: confirmedPaths(risky.map(\.field)), old: original, new: after) { [weak self] reply in
      guard let self else { return }
      self.saving = false
      if reply["ok"] as? Bool == true {
        self.reload()  // drops the edits now in the file; anything typed during the save stays as an edit
        // Saved, with what the save tool wants seen (a cloud-synced folder, channels outside the allowlist).
        let warnings = (reply["warnings"] as? [String]) ?? []
        self.note = warnings.isEmpty ? nil : (warnings.joined(separator: " · "), .warn)
        self.onSaved?()  // markSaved + restart when idle
        return
      }
      if reply["conflict"] as? Bool == true {
        self.reload()  // keeps the edits on top of the new file
        self.note = ("설정 파일이 바뀌어 새로 불러왔어요 · 다시 저장해 주세요", .warn)
        return
      }
      if reply["cancelled"] as? Bool == true {
        self.note = ("저장 안 함", .warn)
        return
      }
      self.note = ((reply["error"] as? String) ?? "저장하지 못했어요", .bad)
    }
  }

  /// A change as the confirm lists it: a channel list by what is added and taken out, by name (Channels.swift).
  private func confirmLine(_ c: (field: Field, old: Any?, new: Any)) -> (Risk, String, Any?, Any?) {
    guard ChannelRules.listIds.contains(c.field.id) else { return (c.field.risk!, c.field.label, c.field.show(c.old), c.field.show(c.new)) }
    let names = ChannelRules.knownNames(jsonGet(original, ChannelRules.namesPath), edits[ChannelRules.namesPath.joined(separator: ".")])
    let words = ChannelRules.confirm(old: c.old, new: c.new, names: names)
    return (c.field.risk!, c.field.label, words.old, words.new)
  }

  /// What the owner saw, for the save tool: each risky field's path, plus the shallowest of its blocks the file does not
  /// have yet (the save tool sees that whole new block change, and it holds exactly the confirmed fields), so nothing is
  /// asked twice.
  private func confirmedPaths(_ fields: [Field]) -> [String] {
    var out = fields.map(\.id)
    for f in fields {
      guard let i = f.path.indices.first(where: { jsonGet(original, Array(f.path[...$0])) == nil }), i < f.path.count - 1 else { continue }
      let block = f.path[...i].joined(separator: ".")
      if !out.contains(block) { out.append(block) }
    }
    return out
  }

  /// Saves only `values` (a step of the first-run guide), everything else as it is on disk: the same risky confirm
  /// (skipped when the caller already showed exactly these values), the same save path, the same restart when idle.
  /// Edits pending in the form stay edits. `done` gets the save tool's reply ({"ok": true, "changed": []}: nothing to save).
  /// `restart` false: nothing the bot reads (a channel's name), so no restart and no 적용 대기.
  func saveFields(
    _ values: [(field: Field, value: Any)], confirmedByCaller: Bool, restart: Bool = true, _ done: @escaping @MainActor ([String: Any]) -> Void
  ) {
    guard !saving else { return done(["ok": false, "error": "다른 저장이 진행 중이에요"]) }
    let list: [(field: Field, old: Any?, new: Any)] = values.compactMap { v in
      let old = jsonGet(original, v.field.path) ?? v.field.fallback
      return canonical(old) == canonical(v.value) ? nil : (v.field, old, v.value)
    }
    if list.isEmpty { return done(["ok": true, "changed": [String]()]) }
    if let bad = list.first(where: { invalid($0.field, $0.new) != nil }) { return done(["ok": false, "error": "\(bad.field.label): \(invalid(bad.field, bad.new)!)"]) }
    let risky = list.filter { isRisky($0.field, old: $0.old, new: $0.new) }
    if !confirmedByCaller && !risky.isEmpty && !confirmRisky(risky.map(confirmLine)) {
      return done(["ok": false, "cancelled": true])
    }
    saving = true
    var after = original
    for c in list { setJSON(&after, c.field.path, c.new) }
    let op: [String: Any] = ["kind": "config", "mode": "patch", "baseSha": sha, "changes": list.map { ["path": $0.field.path, "value": $0.new] }]
    sendConfig(op, confirmed: confirmedPaths(risky.map(\.field)), old: original, new: after) { [weak self] reply in
      guard let self else { return }
      self.saving = false
      if reply["ok"] as? Bool == true {
        self.reload()
        if restart { self.onSaved?() }
      } else if reply["conflict"] as? Bool == true {
        self.reload()
      }
      done(reply)
    }
  }

  /// Raw JSON saves (문서 → 설정 원본) get the same check: risky changes confirmed.
  func confirmRaw(old: String, new: String) -> ConfirmResult {
    guard let o = try? JSONSerialization.jsonObject(with: Data(old.utf8)), let n = try? JSONSerialization.jsonObject(with: Data(new.utf8))
    else { return .proceed([]) }  // unparsable: the script reports it
    let a = flatten(o), b = flatten(n)
    let changedPaths = Set(a.keys).union(b.keys).filter { canonical(a[$0]) != canonical(b[$0]) }
    var risky: [(Risk, String, Any?, Any?)] = []
    var ids: [String] = []
    for f in allFields where f.risk != nil {
      // A field covers its own path and anything under it (maps are flattened per key). Absent reads as the fallback.
      let hit = changedPaths.contains { $0 == f.id || $0.hasPrefix(f.id + ".") }
      let (old, new) = (jsonGet(o, f.path) ?? f.fallback, jsonGet(n, f.path) ?? f.fallback)
      if hit && canonical(old) != canonical(new) && isRisky(f, old: old, new: new) {
        risky.append((f.risk!, f.label, f.show(old), f.show(new)))
        ids.append(f.id)
      }
    }
    // Paths the form does not know (repos, review.doc …) that touch code or accounts.
    if changedPaths.contains(where: { $0 == "repos" || $0.hasPrefix("repos.") }) {
      risky.append((.runsCode, "레포 목록", jsonGet(o, ["repos"]), jsonGet(n, ["repos"])))
      ids.append("repos")
    }
    if risky.isEmpty { return .proceed([]) }
    return confirmRisky(risky) ? .proceed(ids) : .cancel
  }

  private func isRisky(_ f: Field, old: Any?, new: Any?) -> Bool {
    guard f.risk != nil else { return false }
    if let only = f.riskIf { return only(old ?? f.fallback, new ?? f.fallback) }
    return true
  }

  /// A reason the value cannot be saved, or nil.
  private func invalid(_ f: Field, _ v: Any) -> String? {
    switch f.kind {
    case .int: return (v as? Int) == nil ? "숫자만" : ((v as? Int)! < 0 ? "0 이상" : nil)
    case .text: return !f.optional && (v as? String)?.trimmingCharacters(in: .whitespaces).isEmpty == true ? "비어 있어요" : nil
    default: return nil
    }
  }

  private func confirmRisky(_ items: [(Risk, String, Any?, Any?)]) -> Bool {
    let lines = Dictionary(grouping: items, by: { $0.0.rawValue }).sorted { $0.key < $1.key }.map { risk, rows in
      "\(risk)\n" + rows.map { "  • \($0.1): \(shortValue($0.2)) → \(shortValue($0.3))" }.joined(separator: "\n")
    }
    NSApp.activate(ignoringOtherApps: true)
    let a = NSAlert()
    a.messageText = "봇이 하는 일이 바뀌어요"
    a.informativeText = lines.joined(separator: "\n\n") + "\n\n저장하면 봇이 쉴 때 다시 시작하며 적용해요. 이전 설정은 state/edits/에 남아요."
    a.addButton(withTitle: "저장")
    a.addButton(withTitle: "취소")
    return a.runModal() == .alertFirstButtonReturn
  }
}

// MARK: - Views

struct SettingsPanelItems: View {
  @Environment(\.palette) var p
  @ObservedObject var s: SettingsModel
  var body: some View {
    Text("봇").font(TS.captionMedium).foregroundStyle(p.mutedFg).padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 4)
    ForEach(settingsSections) { sec in
      let n = s.changedCount(sec)
      SideItem(icon: sec.icon, label: sec.title, trailing: n > 0 ? "\(n)" : "", trailingColor: n > 0 ? p.fg : nil, selected: s.section == sec.id) {
        s.section = sec.id
      }
    }
    Text("고급").font(TS.captionMedium).foregroundStyle(p.mutedFg).padding(.horizontal, 12).padding(.top, 18).padding(.bottom, 4)
    Text("모든 값은 문서 → 설정 원본(JSON)에서도 고칠 수 있어요. 같은 확인을 거쳐요.")
      .font(TS.caption).foregroundStyle(p.mutedFg).padding(.horizontal, 12).fixedSize(horizontal: false, vertical: true)
    Text("안내").font(TS.captionMedium).foregroundStyle(p.mutedFg).padding(.horizontal, 12).padding(.top, 18).padding(.bottom, 4)
    SideItem(icon: "sparkles", label: "처음 설정 다시 보기") { s.onTutorial?() }
  }
}

struct SettingsHeader: View {
  @Environment(\.palette) var p
  @ObservedObject var s: SettingsModel
  @ObservedObject var m: DashboardModel
  var body: some View {
    let sec = settingsSections.first { $0.id == s.section } ?? settingsSections[0]
    let n = s.changes.count
    HStack(spacing: 8) {
      Text("설정").font(TS.bodyMedium).foregroundStyle(p.fg)
      Text(sec.title).font(TS.body).foregroundStyle(p.mutedFg)
      Spacer()
      if s.saving {
        Text("저장 중…").font(TS.caption).foregroundStyle(p.mutedFg)
      } else if let note = s.note {
        Text(note.0).font(TS.caption).foregroundStyle(p.attention(note.1) ?? p.mutedFg).lineLimit(1).truncationMode(.middle)
      } else if n == 0, let applied = applyState {
        Text(applied).font(TS.caption).foregroundStyle(p.mutedFg).lineLimit(1)
        if m.supervisor?.pendingRestart != nil {
          TextButton(text: "지금 적용") { restartBotAsking(m.supervisor) }.help("봇을 지금 다시 시작해 새 설정을 적용")
        }
      }
      if n > 0 {
        Text("변경 \(n)개").font(TS.caption).foregroundStyle(p.mutedFg)
        TextButton(text: "되돌리기") { s.revert() }
        TextButton(text: "저장", icon: "square.and.arrow.down") { s.save() }.disabled(s.saving).help("저장 (⌘S)")
      }
    }
  }

  /// After a save: 적용 대기 until the bot has started again, then 적용됨 at its start time.
  var applyState: String? {
    guard let saved = s.savedAt else { return nil }
    if let started = m.files.health.flatMap({ msDate($0.startedAt) }), started > saved { return "적용됨 \(timeFmt.string(from: started))" }
    return "저장됨 · 채널 설정 등 일부는 바로, 나머지는 봇이 쉴 때 다시 시작하며 적용"
  }
}

struct SettingsPage: View {
  @Environment(\.palette) var p
  @ObservedObject var s: SettingsModel
  @ObservedObject var m: DashboardModel
  var body: some View {
    let sec = settingsSections.first { $0.id == s.section } ?? settingsSections[0]
    VStack(alignment: .leading, spacing: 12) {
      if let err = s.loadError { Text(err).font(TS.body).foregroundStyle(p.destructive) } else { PresetSettingsRow(s: s) }  // Presets.swift
      Text(sec.about).font(TS.caption).foregroundStyle(p.mutedFg)
      VStack(spacing: 0) {
        if sec.id == "channels" {
          ChannelSettingsView(s: s)  // Channels.swift: the paste field and one row per channel, in place of its fields
        } else if sec.id == "tools" { ToolsSettingsView(s: s)  // ToolsViews.swift: the tool cards and where to add one
        } else {
          ForEach(Array(sec.fields.enumerated()), id: \.element.id) { i, f in
            if i > 0 { Hairline() }
            FieldRow(s: s, f: f)
          }
        }
        if sec.id == "principal" {  // not a config value: the bot's own Claude login, or a token in .env (written only by the save tool)
          Hairline()
          ClaudeRow(s: s, link: m.link)
        }
        if sec.id == "sessions" {  // not config values: the Claude Code hook, the bot's own record of its runs, AGENTS.md
          SessionRows(s: s, m: m)
        }
        if sec.id == "hub" {  // not config values: what the last pass did (state/hub.json), the AGENTS.md line
          HubRows(s: s, m: m)
        }
      }
      .background(p.surface, in: RoundedRectangle(cornerRadius: 8))
      .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(p.surfaceBorder, lineWidth: 1))
    }
    .frame(maxWidth: 760, alignment: .leading)
  }
}

/// One setting: label (with a dot once changed) and help on the left, the control on the right.
struct FieldRow: View {
  @Environment(\.palette) var p
  @ObservedObject var s: SettingsModel
  let f: Field
  var body: some View {
    HStack(alignment: .top, spacing: 16) {
      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 6) {
          Text(f.label).font(TS.body).foregroundStyle(p.fg)
          if s.changed(f) { Circle().fill(p.fg).frame(width: 6, height: 6).help("바뀜 · 아직 저장 안 함") }
          if f.risk != nil { Image(systemName: "checkmark.shield").font(.system(size: 11)).foregroundStyle(p.faint).help("저장 전에 확인: \(f.risk!.rawValue)") }
        }
        if !f.help.isEmpty { Text(f.help).font(TS.caption).foregroundStyle(p.mutedFg).fixedSize(horizontal: false, vertical: true) }
      }
      .frame(width: 260, alignment: .leading)
      Spacer(minLength: 0)
      control.frame(maxWidth: 360, alignment: .trailing)
    }
    .padding(.horizontal, 16).padding(.vertical, 12)
  }

  @ViewBuilder var control: some View {
    let v = s.value(f)
    switch f.kind {
    case .list where f.id == "rex.hosts":  // Rex.swift
      RexHostsControl(s: s, f: f)
    case .bool where f.id == "watcher.enabled":
      HStack(spacing: 10) {
        TextButton(text: "권한 설정 열기", icon: "lock.shield") { openWatcherPermission() }
          .help("전체 디스크 접근 권한 설정을 열고 감시 앱(\(AppInfo.watcherName)) 아이콘을 띄워요 · 아이콘을 목록에 끌어다 놓으세요")
        SwitchControl(on: (v as? Bool) == true) { s.set(f, $0) }
      }
    case .text where f.id == "hub.dir":
      HubDirControl(s: s, f: f)
    case .bool:
      SwitchControl(on: (v as? Bool) == true) { s.set(f, $0) }
    case .options(let options):
      let cur = v as? String ?? ""
      MenuButton(icon: nil, title: cur.isEmpty ? "—" : f.show(cur), options: options.map { o in (o.1, o.0 == cur, { s.set(f, o.0) }) })
    case .choice(let options):
      let cur = v as? String ?? ""
      MenuButton(icon: nil, title: cur.isEmpty ? "—" : cur, options: (options.contains(cur) || cur.isEmpty ? options : [cur] + options).map { o in (o, o == cur, { s.set(f, o) }) })
    case .int(let unit):
      UnitField(text: (v as? NSNumber).map { "\($0.intValue)" } ?? (v as? String ?? ""), unit: unit, generation: s.generation) { t in
        if let n = Int(t.trimmingCharacters(in: .whitespaces)) { s.set(f, n) } else { s.set(f, t) }
      }
    case .text:
      UnitField(text: v as? String ?? "", unit: "", generation: s.generation) { s.set(f, $0) }
    case .list:
      LinesField(text: (v as? [Any])?.map { "\($0)" }.joined(separator: "\n") ?? "", generation: s.generation) { t in
        s.set(f, t.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
      }
    case .map:
      let d = v as? [String: Any] ?? [:]
      LinesField(text: d.keys.sorted().map { "\($0) \(d[$0] ?? "")" }.joined(separator: "\n"), generation: s.generation) { t in
        var out: [String: Any] = [:]
        for line in t.split(separator: "\n") {
          let parts = line.trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 1).map(String.init)
          if parts.count == 2 { out[parts[0]] = parts[1].trimmingCharacters(in: .whitespaces) }
        }
        s.set(f, out)
      }
    }
  }
}

/// 나 › Claude 연결: whether the bot can reach Claude (its own login, or a token in .env; never a token's value), 연결하기
/// for the login (the browser), and a token to paste as the other way. The typed token is cleared the moment it is sent,
/// whatever the outcome.
struct ClaudeRow: View {
  @Environment(\.palette) var p
  @ObservedObject var s: SettingsModel
  @ObservedObject var link: ClaudeLinkModel
  @State private var draft = ""
  @State private var tokenOpen = false
  var body: some View {
    let line = SetupAssist.settingsLine(tokenSet: s.tokenSet, link: link.state)
    let byLogin = link.status?.botLoggedIn == true
    HStack(alignment: .top, spacing: 16) {
      VStack(alignment: .leading, spacing: 3) {
        Text("Claude 연결").font(TS.body).foregroundStyle(p.fg)
        Text("봇이 답을 쓸 때 쓰는 Claude예요. 봇이 이 맥에서 따로 로그인하거나, 토큰을 넣어요. 저장한 토큰은 다시 보이지 않아요.")
          .font(TS.caption).foregroundStyle(p.mutedFg).fixedSize(horizontal: false, vertical: true)
      }
      .frame(width: 260, alignment: .leading)
      Spacer(minLength: 0)
      VStack(alignment: .trailing, spacing: 8) {
        HStack(spacing: 6) {
          if link.loggingIn {
            Spinner()
            Text("브라우저가 열리면 승인해 주세요").font(TS.label).foregroundStyle(p.fg)
          } else if let l = line {
            Image(systemName: l.level == .ok ? "checkmark.circle" : "exclamationmark.circle").font(.system(size: 12)).foregroundStyle(p.attention(l.level) ?? p.mutedFg)
            Text(l.value).font(TS.label).foregroundStyle(p.attention(l.level) ?? p.fg)
          } else {
            Text("확인 중…").font(TS.label).foregroundStyle(p.mutedFg)
          }
        }
        HStack(spacing: 8) {
          if case .failed = link.state, !link.loggingIn {
            TextButton(text: "다시 확인", icon: "arrow.clockwise") { link.refresh(force: true) }.disabled(link.checking)
          }
          if link.loggingIn {
            TextButton(text: "취소") { link.cancelLogin() }
          } else if link.canLogin {
            if byLogin {
              TextButton(text: "다시 연결", icon: "arrow.clockwise") { link.login() }.help("봇의 Claude 로그인을 다시 해요 (브라우저)")
            } else {
              OutlineButton(text: "Claude 연결하기", icon: "person.crop.circle.badge.checkmark") { link.login() }
            }
          }
          if link.canLogin {
            DisclosureButton(text: s.tokenSet == true ? "토큰 바꾸기" : "다른 방법: 토큰 붙여 넣기", open: $tokenOpen)
          }
        }
        if tokenOpen || !link.canLogin {
          HStack(spacing: 8) {
            SetupField(text: $draft, placeholder: s.tokenSet == true ? "새 토큰 붙여넣기" : "토큰 붙여넣기", secure: true, mono: true).onSubmit(send)
            TextButton(text: s.tokenSet == true ? "바꾸기" : "저장", icon: "key") { send() }
              .disabled(draft.isEmpty || s.tokenSaving).opacity(draft.isEmpty || s.tokenSaving ? 0.4 : 1)
          }
          Text("터미널에서 claude setup-token → 나온 토큰 붙여넣기").font(TS.caption).foregroundStyle(p.mutedFg)
        }
        if s.tokenSaving {
          Text("저장 중…").font(TS.caption).foregroundStyle(p.mutedFg)
        } else if let n = s.tokenNote {
          Text(n.0).font(TS.caption).foregroundStyle(p.attention(n.1) ?? p.mutedFg).multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
        }
        if let n = link.loginNote, !link.loggingIn {
          Text(n.0).font(TS.caption).foregroundStyle(p.attention(n.1) ?? p.mutedFg).multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
        }
      }
      .frame(maxWidth: 360, alignment: .trailing)
    }
    .padding(.horizontal, 16).padding(.vertical, 12)
    .onAppear {
      s.refreshToken()
      link.refresh()
    }
  }

  private func send() {
    guard !draft.isEmpty, !s.tokenSaving else { return }
    let token = draft
    draft = ""  // gone from the field at once, saved or not
    s.saveToken(token)
  }
}

/// A hand-drawn switch (Toggle renders as a placeholder offscreen, and this matches the rest of the chrome).
struct SwitchControl: View {
  @Environment(\.palette) var p
  let on: Bool
  let set: (Bool) -> Void
  var body: some View {
    Button { set(!on) } label: {
      Capsule().fill(on ? p.brand : p.surfaceBorder)
        .frame(width: 34, height: 20)
        .overlay(alignment: on ? .trailing : .leading) {
          Circle().fill(.white).frame(width: 16, height: 16).padding(2).shadow(color: .black.opacity(0.15), radius: 1, y: 1)
        }
        .animation(.easeOut(duration: 0.12), value: on)
    }
    .buttonStyle(PressStyle())
    .help(on ? "켬" : "끔")
  }
}

/// A one-line field with a muted unit after it. Edits are pushed as typed; the model keeps only real differences.
struct UnitField: View {
  @Environment(\.palette) var p
  let text: String
  let unit: String
  let generation: Int
  let set: (String) -> Void
  @State private var draft = ""
  @FocusState private var focused: Bool
  var body: some View {
    HStack(spacing: 6) {
      TextField("", text: $draft)
        .textFieldStyle(.plain).font(TS.body.monospacedDigit()).multilineTextAlignment(.trailing)
        .focused($focused)
        .onChange(of: draft) { _, v in if v != text { set(v) } }
        .padding(.horizontal, 8).frame(height: 28)
        .background(p.canvas, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(focused ? p.fg.opacity(0.35) : p.surfaceBorder, lineWidth: 1))
      if !unit.isEmpty { Text(unit).font(TS.caption).foregroundStyle(p.mutedFg) }
    }
    .onAppear { draft = text }
    .onChange(of: generation) { _, _ in draft = text }  // reloaded or reverted
  }
}

/// A few lines of plain text (lists: one item per line).
struct LinesField: View {
  @Environment(\.palette) var p
  let text: String
  let generation: Int
  let set: (String) -> Void
  @State private var draft = ""
  var body: some View {
    CodeEditor(text: $draft, editable: true, inset: NSSize(width: 6, height: 6))
      .frame(height: CGFloat(min(8, max(3, text.split(separator: "\n").count + 1))) * 19 + 16)
      .background(p.canvas, in: RoundedRectangle(cornerRadius: 6))
      .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(p.surfaceBorder, lineWidth: 1))
      .onAppear { draft = text }
      .onChange(of: draft) { _, v in if v != text { set(v) } }
      .onChange(of: generation) { _, _ in draft = text }  // reloaded or reverted; never while typing
  }
}
