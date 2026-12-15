// 설정: the bot's config file as a form, one section at a time. Saves go through the bot's own scripts/app-save.ts
// (validated with the bot's zod schema, written atomically, previous version kept in state/edits/). Changes that widen
// what the bot does under the owner's name, loosen what an installed pack may carry out, run programs, feed private
// material to the answering model or cost more are listed for a confirm first. A saved config applies at the bot's next
// start: the app restarts it as soon as nothing is in flight.

import AppKit
import SwiftUI

/// Why a change needs a second look (shown in the confirm, grouped). A pack's settings name one by its case name.
enum Risk: String, CaseIterable {
  case identity = "봇이 누구로 말하는지"
  case asOwner = "내 이름으로 답하거나 승인하는 범위"
  case actions = "승인하고 실행하는 작업과 그 한도"
  case runsCode = "실행하는 프로그램과 접속하는 곳"
  case privateData = "답변 모델이 읽게 되는 내 자료"
  case cost = "모델 비용"
}

struct Field: Identifiable {
  enum Kind {
    case text
    case int(String)
    /// A decimal amount kept as a string (a pack's limits), with its unit.
    case amount(String)
    case bool
    case choice([String])
    /// A fixed set of values shown by name: (value, label).
    case options([(String, String)])
    /// [String], one per line.
    case list
    /// {String: String}, "key 값" per line.
    case map
    /// Shown, never written from here (the save script refuses it too).
    case locked
  }
  let path: [String]
  let label: String
  let kind: Kind
  var help = ""
  var risk: Risk? = nil
  /// Amount caps: only raising them needs the confirm.
  var riskOnRaise = false
  /// Text that may be left empty: empty removes the key.
  var optional = false
  /// What the bot uses while the key is absent (shown, and setting it is no change).
  var fallback: Any? = nil
  /// Only this change (old, new; absent → fallback) needs the confirm, e.g. switching to live.
  var riskIf: ((Any?, Any?) -> Bool)? = nil
  var id: String { path.joined(separator: ".") }

  /// A value as the confirm shows it: an option's name, else shortValue.
  func show(_ v: Any?) -> String {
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

/// Settings sections an installed pack brings for its own config keys, from the build's pack-settings.json (build.sh
/// PACK_SETTINGS; a default build has none):
///   {"sections": [{"id", "title", "icon" (SF Symbol), "about", "fields": [{"path": [...], "label",
///     "kind": "text" | "int" | "amount" | "bool" | "list" | "locked", "unit"?, "help"?, "risk"? (a Risk case name),
///     "riskOnRaise"?, "optional"?}]}]}
/// An amount's unit defaults to the build's TOKEN_SYMBOL. A field of another kind is left out; a risk not named here still
/// asks (as .actions). Sections whose id is taken are skipped.
func packSections(_ data: Data?, taken: Set<String> = []) -> [SettingsSection] {
  struct PackField: Decodable {
    let path: [String]
    let label, kind: String
    let unit, help, risk: String?
    let riskOnRaise, optional: Bool?
  }
  struct PackSection: Decodable {
    let id, title, icon, about: String
    let fields: [PackField]
  }
  struct PackSettings: Decodable { let sections: [PackSection] }
  guard let data, let pack = try? JSONDecoder().decode(PackSettings.self, from: data) else { return [] }
  return pack.sections.filter { !taken.contains($0.id) }.map { s in
    SettingsSection(
      id: s.id, title: s.title, icon: s.icon, about: s.about,
      fields: s.fields.compactMap { f in
        let kind: Field.Kind
        switch f.kind {
        case "text": kind = .text
        case "int": kind = .int(f.unit ?? "")
        case "amount": kind = .amount(f.unit ?? AppInfo.tokenSymbol)
        case "bool": kind = .bool
        case "list": kind = .list
        case "locked": kind = .locked
        default: return nil
        }
        let risk = f.risk.map { name in Risk.allCases.first { "\($0)" == name } ?? .actions }
        return Field(
          path: f.path, label: f.label, kind: kind, help: f.help ?? "", risk: risk, riskOnRaise: f.riskOnRaise ?? false,
          optional: f.optional ?? false)
      })
  }
}

let settingsSections: [SettingsSection] = {
  let base = builtInSections
  // A pack's sections go after PR 리뷰.
  let at = (base.firstIndex { $0.id == "review" } ?? base.count - 1) + 1
  let pack = packSections(
    Bundle.main.url(forResource: "pack-settings", withExtension: "json").flatMap { try? Data(contentsOf: $0) }, taken: Set(base.map(\.id)))
  return Array(base[..<at]) + pack + Array(base[at...])
}()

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
    Field(path: ["trigger", "channels"], label: "답하는 채널", kind: .list, help: "채널 ID, 한 줄에 하나. 여기서 나를 부르면 답해요", risk: .asOwner),
    Field(path: ["trigger", "questionChannels"], label: "질문에 답하는 채널", kind: .list, help: "나를 부르지 않은 질문에도 답하는 채널", risk: .asOwner),
    Field(path: ["trigger", "dms"], label: "1:1 DM에 답하기", kind: .bool, risk: .asOwner),
    Field(path: ["trigger", "channelNames"], label: "채널 이름", kind: .map, help: "화면에 보일 이름. 한 줄에 'ID 이름'"),
    Field(path: ["trigger", "posterModel"], label: "게시 모델", kind: .choice(models), help: "답을 Slack에 올리는 단계", risk: .cost),
  ]),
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
  SettingsSection(id: "knowledge", title: "팀 지식", icon: "books.vertical", about: "봇이 답할 때 읽는 자료를 어디서 모으는지", fields: [
    Field(path: ["knowledge", "channels"], label: "결정을 모으는 채널", kind: .list, risk: .privateData),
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
  SettingsSection(id: "review", title: "PR 리뷰", icon: "checklist", about: "요청받은 PR 리뷰와 GitHub 게시", fields: [
    Field(path: ["review", "enabled"], label: "리뷰 받기", kind: .bool, risk: .asOwner),
    Field(path: ["review", "autoApprove"], label: "문제 없으면 자동 승인", kind: .bool, help: "내 GitHub 계정으로 APPROVE", risk: .asOwner),
    Field(path: ["review", "ownerAutoPost"], label: "내 요청은 코멘트 자동 게시", kind: .bool, help: "✅ 없이 내 계정으로 코멘트", risk: .asOwner),
    Field(path: ["review", "repos"], label: "리뷰하는 레포", kind: .list, risk: .runsCode),
    Field(path: ["review", "claudeModel"], label: "검증 모델", kind: .choice(models), risk: .cost),
    Field(path: ["review", "codeReviewLevel"], label: "코드 리뷰 수준", kind: .choice(reviewLevels), risk: .cost),
    Field(path: ["review", "agyModel"], label: "Gemini 모델", kind: .text, risk: .cost),
    Field(path: ["review", "agyFullCheckout"], label: "Gemini에 전체 코드 보여주기", kind: .bool, help: "끄면 PR 정보와 diff만", risk: .privateData),
    Field(path: ["review", "agyBin"], label: "agy 실행 파일", kind: .text, risk: .runsCode),
    Field(path: ["review", "timeoutMin"], label: "리뷰 제한 시간", kind: .int("분")),
    Field(path: ["review", "maxDiffKb"], label: "diff 한도", kind: .int("KB")),
    Field(path: ["review", "maxQueue"], label: "대기열 한도", kind: .int("개")),
    Field(path: ["review", "approvalTtlHours"], label: "✅ 기다리는 시간", kind: .int("시간")),
  ]),
]

private let allFields: [Field] = settingsSections.flatMap(\.fields)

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
  /// 나 › Claude 토큰: whether the data root's .env has one (nil: not looked yet). Never the token itself.
  @Published private(set) var tokenSet: Bool?
  @Published private(set) var tokenSaving = false
  @Published private(set) var tokenNote: (String, Level)?
  /// After a token save went through: restart the bot when idle, as a config save does.
  var onTokenSaved: (() -> Void)?

  init() { reload() }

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
    if !risky.isEmpty && !confirmRisky(risky.map { ($0.field.risk!, $0.field.label, $0.field.show($0.old), $0.field.show($0.new)) }) { return }
    saving = true
    // Frozen here: what the owner confirmed is exactly what is sent (and resent).
    var after = original
    for c in list { setJSON(&after, c.field.path, c.new) }
    let changes: [[String: Any]] = list.map { $0.new is NSNull ? ["path": $0.field.path, "delete": true] : ["path": $0.field.path, "value": $0.new] }
    let op: [String: Any] = ["kind": "config", "mode": "patch", "baseSha": sha, "changes": changes]
    sendConfig(op, confirmed: risky.map(\.field.id), old: original, new: after) { [weak self] reply in
      guard let self else { return }
      self.saving = false
      if reply["ok"] as? Bool == true {
        self.reload()  // drops the edits now in the file; anything typed during the save stays as an edit
        self.note = nil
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

  /// Raw JSON saves (문서 → 설정 원본) get the same check: locked paths refused, risky changes confirmed.
  func confirmRaw(old: String, new: String) -> ConfirmResult {
    guard let o = try? JSONSerialization.jsonObject(with: Data(old.utf8)), let n = try? JSONSerialization.jsonObject(with: Data(new.utf8))
    else { return .proceed([]) }  // unparsable: the script reports it
    let a = flatten(o), b = flatten(n)
    let changedPaths = Set(a.keys).union(b.keys).filter { canonical(a[$0]) != canonical(b[$0]) }
    if let locked = allFields.first(where: { if case .locked = $0.kind { return changedPaths.contains($0.id) } else { return false } }) {
      let alert = NSAlert()
      alert.messageText = "\(locked.label)은(는) 바꿀 수 없어요"
      alert.informativeText = locked.help
      alert.runModal()
      return .cancel
    }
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
    if f.riskOnRaise, let o = Double("\(old ?? "")"), let n = Double("\(new ?? "")") { return n > o }
    return true
  }

  /// A reason the value cannot be saved, or nil.
  private func invalid(_ f: Field, _ v: Any) -> String? {
    switch f.kind {
    case .int: return (v as? Int) == nil ? "숫자만" : ((v as? Int)! < 0 ? "0 이상" : nil)
    case .amount: return Double(v as? String ?? "").map { $0 < 0 ? "0 이상" : nil } ?? "숫자만"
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
      if let err = s.loadError { Text(err).font(TS.body).foregroundStyle(p.destructive) }
      Text(sec.about).font(TS.caption).foregroundStyle(p.mutedFg)
      VStack(spacing: 0) {
        ForEach(Array(sec.fields.enumerated()), id: \.element.id) { i, f in
          if i > 0 { Hairline() }
          FieldRow(s: s, f: f)
        }
        if sec.id == "principal" {  // not a config value: it lives in .env, written only by app-save
          Hairline()
          TokenRow(s: s)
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
    case .bool where f.id == "watcher.enabled":
      HStack(spacing: 10) {
        // The grant is given by hand: show the watcher app in Finder, next to the settings pane it is dragged into.
        TextButton(text: "권한 설정 열기", icon: "lock.shield") {
          if let w = AppPaths.watcherSpec() { NSWorkspace.shared.activateFileViewerSelecting([w.app]) }
          if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") { NSWorkspace.shared.open(u) }
        }
        .help("감시 앱(\(AppInfo.watcherName))을 Finder에서 보여 주고 전체 디스크 접근 권한 설정을 열어요 · 목록에 끌어다 놓으세요")
        SwitchControl(on: (v as? Bool) == true) { s.set(f, $0) }
      }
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
    case .amount(let unit):
      UnitField(text: v as? String ?? "", unit: unit, generation: s.generation) { s.set(f, $0.trimmingCharacters(in: .whitespaces)) }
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
    case .locked:
      HStack(spacing: 6) {
        Image(systemName: "lock").font(.system(size: 11)).foregroundStyle(p.faint)
        Text(lockedText(v)).font(TS.body.monospacedDigit()).foregroundStyle(p.mutedFg).lineLimit(1).truncationMode(.middle)
      }
    }
  }

  /// A URL can carry a key: show its host only.
  func lockedText(_ v: Any?) -> String {
    if let str = v as? String, let host = URL(string: str)?.host { return host }
    return shortValue(v)
  }
}

/// 나 › Claude 토큰: whether .env has one (never its value) and a field to replace it. The typed token is cleared the
/// moment it is sent, whatever the outcome.
struct TokenRow: View {
  @Environment(\.palette) var p
  @ObservedObject var s: SettingsModel
  @State private var draft = ""
  var body: some View {
    HStack(alignment: .top, spacing: 16) {
      VStack(alignment: .leading, spacing: 3) {
        Text("Claude 토큰").font(TS.body).foregroundStyle(p.fg)
        Text("터미널에서 claude setup-token → 나온 토큰 붙여넣기. 저장한 값은 다시 보이지 않아요.")
          .font(TS.caption).foregroundStyle(p.mutedFg).fixedSize(horizontal: false, vertical: true)
      }
      .frame(width: 260, alignment: .leading)
      Spacer(minLength: 0)
      VStack(alignment: .trailing, spacing: 8) {
        HStack(spacing: 6) {
          switch s.tokenSet {
          case .some(true):
            Image(systemName: "checkmark.circle").font(.system(size: 12)).foregroundStyle(p.mutedFg)
            Text("설정됨").font(TS.label).foregroundStyle(p.fg)
          case .some(false):
            Image(systemName: "exclamationmark.circle").font(.system(size: 12)).foregroundStyle(p.warning)
            Text("없음 — 답을 쓰려면 필요해요").font(TS.label).foregroundStyle(p.warning)
          case .none:
            Text("확인 중…").font(TS.label).foregroundStyle(p.mutedFg)
          }
        }
        HStack(spacing: 8) {
          SetupField(text: $draft, placeholder: "새 토큰 붙여넣기", secure: true, mono: true).onSubmit(send)
          TextButton(text: "바꾸기", icon: "key") { send() }
            .disabled(draft.isEmpty || s.tokenSaving).opacity(draft.isEmpty || s.tokenSaving ? 0.4 : 1)
        }
        if s.tokenSaving {
          Text("저장 중…").font(TS.caption).foregroundStyle(p.mutedFg)
        } else if let n = s.tokenNote {
          Text(n.0).font(TS.caption).foregroundStyle(p.attention(n.1) ?? p.mutedFg)
            .multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
        }
      }
      .frame(maxWidth: 360, alignment: .trailing)
    }
    .padding(.horizontal, 16).padding(.vertical, 12)
    .onAppear { s.refreshToken() }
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
