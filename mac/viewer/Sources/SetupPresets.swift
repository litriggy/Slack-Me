// 시작하기 › 설정 프리셋: 절약 · 추천 · 최고 품질 (Presets.swift), 추천 unless the owner picks another; 자세히 changes the
// models, thinking levels and the main cadences on top of it. The switches no preset turns on are on the card, off, for
// the owner to decide. Personal lists come from what setup found: the review repos are the repos 시작 sends, the work
// projects their folders on this Mac. 시작 writes it all right after init made the config, with the save tool's config
// patch (the op 설정 sends): the bot's template and init stay as they are and an install set up before keeps its config.
// The same patch carries what init cannot take of the channels' switches (질문 and 결정 channels, Channels.swift).

import AppKit
import SwiftUI

/// What 시작 does outside the page: the save tool, the config init made, the 지식 폴더 rules, the login item. The
/// selftest's fakes replace them.
struct SetupIO {
  var send: @MainActor (_ op: [String: Any], _ done: @escaping @MainActor ([String: Any]) -> Void) -> Void = { BotScript.run($0, $1) }
  var readConfig: () -> Data? = { FileManager.default.contents(atPath: configURL.path) }
  /// The default 지식 폴더 location passes its rules with these work projects (else the save tool would refuse the patch).
  var hubUsable: (_ projects: [String]) -> Bool = { Hub.check(dir: Hub.defaultDir, home: AppPaths.home, dataRoot: AppPaths.dataRoot, projectRoots: $0).usable }
  var addsLoginItem = true
}

/// The card's choice: a preset, what was changed under 자세히, and the switches no preset turns on.
struct SetupPreset: Equatable {
  /// Another preset starts over from its own values.
  var kind = PresetKind.recommended {
    didSet { if kind != oldValue { tweaks = [:] } }
  }
  /// Changed under 자세히, on top of the preset (config path → value).
  private(set) var tweaks: [String: PresetValue] = [:]
  /// Off unless the owner turns them on here.
  var sessionMemory = false
  var hubCollect = false
  var autoApprove = false
  var ownerAutoPost = false

  func value(_ id: String) -> PresetValue? { tweaks[id] ?? Presets.value(kind, id) }
  mutating func set(_ id: String, _ v: PresetValue) { tweaks[id] = v == Presets.value(kind, id) ? nil : v }
  mutating func resetTweaks() { tweaks = [:] }

  private func number(_ id: String) -> Int { if case .number(let n)? = value(id) { return n } else { return 0 } }
  private func text(_ id: String) -> String { if case .text(let s)? = value(id) { return s } else { return "" } }

  /// "깊게 opus·high · 빠르게 sonnet·medium · 고르기 haiku · 리뷰 opus·high"
  var modelsLine: String {
    "깊게 \(text("answer.model"))·\(text("answer.deepEffort")) · 빠르게 \(text("answer.quickModel"))·\(text("answer.quickEffort")) · 고르기 \(text("answer.routerModel")) · 리뷰 \(text("review.claudeModel"))·\(text("review.codeReviewLevel"))"
  }
  /// The models of the jobs that are not answers (under 자세히: every model 시작 writes is on the card).
  var othersLine: String {
    "그 밖의 모델: 게시 \(text("trigger.posterModel")) · 팀 결정 정리 \(text("knowledge.model")) · 대화 결정 \(text("knowledge.chatDecisions.model")) · 작업 기록 \(text("sessionMemory.model")) · 자료 요약 \(text("hub.docsModel"))"
  }
  /// "낮 3분 · 밤 15분마다 확인 · 팀 결정 30분마다 정리"
  var cadenceLine: String {
    let d = { (id: String) in duration(Double(self.number(id))) }
    return "낮 \(d("poll.daySec")) · 밤 \(d("poll.nightSec"))마다 확인 · 팀 결정 \(d("knowledge.intervalSec"))마다 정리"
  }

  /// Everything 시작 writes, in 설정's order: every preset value (the card's changes on top, 낮 최대 간격 never under 낮
  /// 간격), the switches as the owner left them, then the review repos and the work projects. The 지식 폴더 values only
  /// when its default folder passes the rules: otherwise it stays unset and off.
  func values(repos: [String], projects: [SetupFolder], hubUsable: Bool, configRepos: Any? = nil) -> [PresetSetting] {
    var out: [PresetSetting] = []
    for row in Presets.rows {
      if row.path.first == "hub" && !hubUsable { continue }
      var v = (tweaks[row.id] ?? row.value(kind)).json
      switch row.id {
      case "sessionMemory.enabled": v = sessionMemory
      case "review.autoApprove": v = autoApprove
      case "review.ownerAutoPost": v = ownerAutoPost
      case "poll.dayMaxSec": v = max(number("poll.dayMaxSec"), number("poll.daySec"))
      case _ where row.id.hasPrefix("hub.collect."): v = hubCollect
      default: break
      }
      out.append(PresetSetting(path: row.path, value: v))
    }
    out.append(PresetSetting(path: ["review", "repos"], value: repos))
    out.append(PresetSetting(path: ["projects"], value: SetupPreset.projects(projects, configRepos: configRepos)))
    return out
  }

  /// 설정 › 프로젝트 from setup: a project per folder (named by the folder, made unique), with the configured repos (by
  /// name, from the config init made) whose slug is one found in that folder; a slug the config lacks adds nothing.
  static func projects(_ folders: [SetupFolder], configRepos: Any?) -> [[String: Any]] {
    let repos = (configRepos as? [Any] ?? []).compactMap { $0 as? [String: Any] }
    var out: [WorkProject] = []
    for f in folders {
      let mine = f.slugs.compactMap { slug in repos.first { ($0["slug"] as? String)?.lowercased() == slug.lowercased() }?["name"] as? String }
      out.append(WorkProject(name: ProjectRules.name(forFolder: f.dir, taken: out.map(\.name)), dirs: [f.dir], repos: mine))
    }
    return WorkProject.json(out)
  }

  /// The personal lists from what setup found, nothing invented: the repos 시작 sends (ticked, then typed, each once) as
  /// owner/repo, and the ticked ones' folders on this Mac (~/… under home), each once with the repos found there.
  static func prefill(_ items: [SetupRepoItem], typed: String, home: String) -> (repos: [String], projects: [SetupFolder]) {
    func slug(_ u: String) -> String { u.hasPrefix(SetupAssist.github) ? String(u.dropFirst(SetupAssist.github.count)) : u }
    var urls: [String] = []
    for u in items.filter(\.checked).map(\.url) + SetupModel.parseRepos(typed).repos where !urls.contains(u) { urls.append(u) }
    var projects: [SetupFolder] = []
    for r in items where r.checked {
      guard let lp = r.localPath?.trimmingCharacters(in: .whitespacesAndNewlines), lp.hasPrefix("/") || lp.hasPrefix("~/") else { continue }
      let p = lp.hasPrefix("~/") ? lp : Hub.tilde(lp, home: home)
      if let i = projects.firstIndex(where: { $0.dir == p }) {
        if !projects[i].slugs.contains(slug(r.url)) { projects[i].slugs.append(slug(r.url)) }
      } else {
        projects.append(SetupFolder(dir: p, slugs: [slug(r.url)]))
      }
    }
    return (urls.map(slug), projects)
  }
}

/// A ticked repo's folder on this Mac, and the repos (owner/repo) found in it.
struct SetupFolder: Equatable {
  let dir: String
  var slugs: [String]
}

extension SetupModel {
  /// The preset into the config init just made (Presets.request), through the save tool, with the channels' 질문 and
  /// 결정 choices init could not take. `next` gets nil once it is in, else why not: setup goes on either way (the config
  /// exists), never stranded on a confirm or a retry loop. Without the patch init's channels stand: 결정 in every one.
  func savePreset(_ next: @escaping @MainActor (String?) -> Void) {
    let channels = SetupAssist.channelChoices(channelItems)
    sendPreset(again: true, hub: true) { why in
      next(why.map { channels ? $0 + " · 채널의 질문·결정 선택도 저장되지 않아 고른 채널 모두에서 결정을 모아요 · 설정 › 채널에서 다시 골라 주세요" : $0 })
    }
  }

  private func sendPreset(again: Bool, hub: Bool, _ next: @escaping @MainActor (String?) -> Void) {
    guard let data = io.readConfig(), let config = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
      return next("설정 파일을 읽지 못했어요")
    }
    let found = SetupPreset.prefill(repoItems, typed: repos, home: AppPaths.home)
    let values =
      preset.values(
        repos: found.repos, projects: found.projects, hubUsable: hub && io.hubUsable(found.projects.map(\.dir)), configRepos: config["repos"])
      + SetupAssist.channelSettings(channelItems)
    let setsHub = values.contains { $0.path.first == "hub" }
    guard let op = Presets.request(values, config: config, baseSha: sha256Hex(data)) else { return next(nil) }
    io.send(op) { [weak self] reply in
      guard let self else { return }
      if reply["ok"] as? Bool == true { return next(nil) }
      // Nothing else writes the config during setup: a conflict or a save in progress is tried once more.
      if again, reply["conflict"] as? Bool == true || (reply["error"] as? String)?.contains("진행 중") == true {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { MainActor.assumeIsolated { self.sendPreset(again: false, hub: hub, next) } }
        return
      }
      if let paths = reply["needsConfirm"] as? [String] { return next("확인이 필요하다고 해요: " + paths.joined(separator: ", ")) }
      // The 지식 폴더's folder rules are the save tool's to judge: refused with its values, the rest goes once more
      // without them (the folder stays unset and off).
      if setsHub { return self.sendPreset(again: again, hub: false, next) }
      next((reply["error"] as? String) ?? "저장하지 못했어요")
    }
  }
}

// MARK: - The card

/// 시작하기 › 설정 프리셋: [절약 | 추천 | 최고 품질], what the picked one sets, 자세히 for the main values, the switches the
/// owner turns on, and the lists setup fills from the repos.
struct SetupPresetCard: View {
  @Environment(\.palette) var p
  @ObservedObject var s: SetupModel

  /// A row under 자세히: a value and, for a model, its thinking level beside it.
  struct Row {
    let title: String
    let id: String
    var level: String? = nil
    /// A cadence in seconds: its choices.
    var seconds: [Int]? = nil
  }

  static let models: [Row] = [
    Row(title: Presets.field(["answer", "model"])?.label ?? "깊게 답할 때", id: "answer.model", level: "answer.deepEffort"),
    Row(title: Presets.field(["answer", "quickModel"])?.label ?? "빠르게 답할 때", id: "answer.quickModel", level: "answer.quickEffort"),
    Row(title: Presets.field(["answer", "routerModel"])?.label ?? "고르는 모델", id: "answer.routerModel"),
    Row(title: "PR 리뷰 · " + (Presets.field(["review", "claudeModel"])?.label ?? "검증 모델"), id: "review.claudeModel", level: "review.codeReviewLevel"),
  ]
  static let cadences: [Row] = [
    Row(title: Presets.field(["poll", "daySec"])?.label ?? "낮 간격", id: "poll.daySec", seconds: [60, 120, 180, 300, 600]),
    Row(title: Presets.field(["poll", "nightSec"])?.label ?? "밤 간격", id: "poll.nightSec", seconds: [300, 600, 900, 1800, 3600]),
    Row(title: "팀 결정 " + (Presets.field(["knowledge", "intervalSec"])?.label ?? "정리 간격"), id: "knowledge.intervalSec", seconds: [900, 1800, 3600, 7200]),
  ]
  static let column: CGFloat = 104

  var body: some View {
    SetupGroup(title: "설정 프리셋", about: "모델과 확인·정리 주기를 한 번에 정해요 · 설정에서 언제든 바꿀 수 있어요") {
      head
      if s.presetOpen {
        Hairline()
        details
      }
      Hairline()
      switches
      Hairline()
      found
    }
  }

  var head: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 10) {
        Seg(items: PresetKind.allCases.map { ($0, $0.title) }, selection: $s.preset.kind)
        if !s.preset.tweaks.isEmpty { Text("바꾼 값 \(s.preset.tweaks.count)개").font(TS.caption).foregroundStyle(p.mutedFg) }
        Spacer(minLength: 8)
        DisclosureButton(text: "자세히", open: $s.presetOpen)
      }
      VStack(alignment: .leading, spacing: 3) {
        Text(s.preset.kind.about).font(TS.body).foregroundStyle(p.fg).fixedSize(horizontal: false, vertical: true)
        Text(s.preset.modelsLine).font(TS.caption).foregroundStyle(p.mutedFg).fixedSize(horizontal: false, vertical: true)
        Text(s.preset.cadenceLine).font(TS.caption).foregroundStyle(p.mutedFg).fixedSize(horizontal: false, vertical: true)
      }
    }
    .padding(.horizontal, 16).padding(.vertical, 12)
  }

  var details: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 8) {
        Spacer(minLength: 0)
        Text("모델").frame(width: Self.column, alignment: .leading)
        Text("생각 수준").frame(width: Self.column, alignment: .leading)
      }
      .font(TS.caption).foregroundStyle(p.faint).padding(.top, 10).padding(.bottom, 2)
      ForEach(Array(Self.models.enumerated()), id: \.offset) { _, r in row(r) }
      Text("확인과 정리 주기").font(TS.caption).foregroundStyle(p.faint).padding(.top, 10).padding(.bottom, 2)
      ForEach(Array(Self.cadences.enumerated()), id: \.offset) { _, r in row(r) }
      Text(s.preset.othersLine).font(TS.caption).foregroundStyle(p.mutedFg).fixedSize(horizontal: false, vertical: true).padding(.top, 10)
      Text(SetupPresets.levelHelp).font(TS.caption).foregroundStyle(p.mutedFg).fixedSize(horizontal: false, vertical: true).padding(.top, 4)
      HStack(spacing: 8) {
        Text("나머지(답변 한도, 기록·정리 주기, PR 리뷰 한도 등)는 프리셋대로 넣어요 · 설정에서 하나씩 바꿀 수 있어요").font(TS.caption).foregroundStyle(p.faint)
          .fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 8)
        if !s.preset.tweaks.isEmpty {
          TextButton(text: "프리셋대로 되돌리기", icon: "arrow.uturn.backward") { s.preset.resetTweaks() }
        }
      }
      .padding(.top, 4)
    }
    .padding(.horizontal, 16).padding(.bottom, 12)
  }

  func row(_ r: Row) -> some View {
    HStack(spacing: 8) {
      Text(r.title).font(TS.body).foregroundStyle(p.fg)
      Spacer(minLength: 8)
      picker(r.id, seconds: r.seconds).frame(width: Self.column, alignment: .leading)
      Group {
        if let level = r.level { picker(level) } else { Color.clear.frame(height: 1) }
      }
      .frame(width: Self.column, alignment: .leading)
    }
    .padding(.vertical, 5)
  }

  /// 설정's own control for a choice (MenuButton): the field's choices, or the cadence's, shown as durations.
  func picker(_ id: String, seconds: [Int]? = nil) -> some View {
    let cur = s.preset.value(id)
    let path = id.split(separator: ".").map(String.init)
    let options: [(PresetValue, String)]
    if let seconds {
      var all = seconds
      if case .number(let n)? = cur, !seconds.contains(n) { all.insert(n, at: 0) }
      options = all.map { (PresetValue.number($0), duration(Double($0))) }
    } else {
      var choices = SetupPresets.choices(path)
      if case .text(let t)? = cur, !choices.contains(t) { choices.insert(t, at: 0) }
      options = choices.map { (PresetValue.text($0), $0) }
    }
    let title = options.first { $0.0 == cur }?.1 ?? "—"
    return MenuButton(icon: nil, title: title, options: options.map { o in (o.1, o.0 == cur, { s.preset.set(id, o.0) }) })
      .help(Presets.field(path)?.label ?? "")
  }

  var switches: some View {
    VStack(alignment: .leading, spacing: 0) {
      Text("직접 켜는 기능 · 어느 프리셋도 켜지 않아요").font(TS.caption).foregroundStyle(p.faint).padding(.top, 10).padding(.bottom, 4)
      toggle(Presets.field(["sessionMemory", "enabled"])?.label ?? "작업 기록", "켜면 내 Claude Code 작업 세션에서 결정·결과를 정리해 답할 때도 써요", $s.preset.sessionMemory)
      toggle("지식 폴더에 내 메모 모으기", "지식 폴더를 켜면 Claude 메모·계획·노트·압축 요약도 함께 모아요", $s.preset.hubCollect)
      toggle(Presets.field(["review", "autoApprove"])?.label ?? "문제 없으면 자동 승인", "PR 리뷰에 문제가 없으면 내 GitHub 계정으로 바로 승인해요", $s.preset.autoApprove)
      toggle(Presets.field(["review", "ownerAutoPost"])?.label ?? "내 요청은 코멘트 자동 게시", "내가 요청한 리뷰는 내 확인 없이 내 계정으로 코멘트를 올려요", $s.preset.ownerAutoPost)
    }
    .padding(.horizontal, 16).padding(.bottom, 8)
  }

  func toggle(_ title: String, _ about: String, _ on: Binding<Bool>) -> some View {
    HStack(alignment: .center, spacing: 12) {
      VStack(alignment: .leading, spacing: 2) {
        Text(title).font(TS.body).foregroundStyle(p.fg)
        Text(about).font(TS.caption).foregroundStyle(p.mutedFg).fixedSize(horizontal: false, vertical: true)
      }
      Spacer(minLength: 8)
      SwitchControl(on: on.wrappedValue) { on.wrappedValue = $0 }
    }
    .padding(.vertical, 6)
  }

  var found: some View {
    let f = SetupPreset.prefill(s.repoItems, typed: s.repos, home: AppPaths.home)
    let text =
      f.repos.isEmpty
      ? "체크한 레포가 없어 PR 리뷰 레포와 작업 프로젝트는 비워 둬요 · 설정에서 넣을 수 있어요"
      : "PR 리뷰 레포: 체크한 레포 \(f.repos.count)개 · 작업 프로젝트: " + (f.projects.isEmpty ? "이 맥에 있는 폴더가 없어 비워 둬요" : "그중 이 맥에 있는 폴더 \(f.projects.count)개")
    return HStack(spacing: 8) {
      Image(systemName: "tray.full").font(.system(size: 12)).foregroundStyle(p.mutedFg)
      Text(text).font(TS.caption).foregroundStyle(p.mutedFg).fixedSize(horizontal: false, vertical: true)
      Spacer(minLength: 0)
    }
    .padding(.horizontal, 16).padding(.vertical, 10)
  }
}

enum SetupPresets {
  static let levelHelp = "생각 수준: 더 깊게 생각할수록 답이 좋아지지만 느려지고 비용이 커져요"

  /// 설정's choices for a field (the card offers exactly what 설정 does).
  static func choices(_ path: [String]) -> [String] {
    if case .choice(let options)? = Presets.field(path)?.kind { return options }
    return []
  }
}

#if SLACKME_SELFTEST
// MARK: - Selftest

/// The card's values and lines, the personal lists from setup, and the requests 시작 sends (with fakes: nothing is
/// written, no login item is made). Made-up ids, repos and folders only.
@MainActor
func setupPresetsSelftest(_ check: (String, Bool) -> Void) {
  var p = SetupPreset()
  check("setup preset: 추천 by default, its lines", p.kind == .recommended && SetupModel().preset == p
    && p.modelsLine == "깊게 opus·high · 빠르게 sonnet·medium · 고르기 haiku · 리뷰 opus·high"
    && p.cadenceLine == "낮 3분 · 밤 15분마다 확인 · 팀 결정 30분마다 정리"
    && p.othersLine == "그 밖의 모델: 게시 haiku · 팀 결정 정리 sonnet · 대화 결정 sonnet · 작업 기록 sonnet · 자료 요약 sonnet")
  p.kind = .saving
  let saving = (p.modelsLine, p.cadenceLine, p.othersLine)
  p.kind = .best
  check("setup preset: 절약 and 최고 품질 say what they set (every model the patch writes is on the card)",
    saving == ("깊게 sonnet·medium · 빠르게 sonnet·low · 고르기 haiku · 리뷰 sonnet·medium", "낮 5분 · 밤 30분마다 확인 · 팀 결정 1시간마다 정리",
      "그 밖의 모델: 게시 haiku · 팀 결정 정리 haiku · 대화 결정 haiku · 작업 기록 haiku · 자료 요약 haiku")
      && p.modelsLine == "깊게 opus·xhigh · 빠르게 opus·high · 고르기 sonnet · 리뷰 opus·xhigh" && p.cadenceLine == "낮 2분 · 밤 10분마다 확인 · 팀 결정 15분마다 정리"
      && p.othersLine == "그 밖의 모델: 게시 haiku · 팀 결정 정리 opus · 대화 결정 opus · 작업 기록 opus · 자료 요약 opus"
      // the two lines name 4 + 5 models: every model row of the table
      && Presets.rows.filter { if case .model? = PresetRule.all[$0.id] { return true } else { return false } }.count == 9)
  p.set("answer.model", "sonnet")
  p.set("answer.quickModel", "opus")  // as 최고 품질 has it: no change
  check("setup preset: a change under 자세히 counts once; another preset starts over",
    p.tweaks == ["answer.model": "sonnet"] && p.value("answer.model") == "sonnet" && { var q = p; q.kind = .saving; return q.tweaks.isEmpty }())
  check("setup preset: every choice on the card is one of 설정's",
    SetupPresetCard.models.allSatisfy { r in
      PresetKind.allCases.allSatisfy { k in
        ([r.id] + (r.level.map { [$0] } ?? [])).allSatisfy { id in
          if case .text(let t)? = Presets.value(k, id) { return SetupPresets.choices(id.split(separator: ".").map(String.init)).contains(t) } else { return false }
        }
      }
    } && SetupPresetCard.cadences.allSatisfy { r in PresetKind.allCases.allSatisfy { k in
      if case .number(let n)? = Presets.value(k, r.id) { return r.seconds?.contains(n) == true } else { return false } } })

  // The personal lists, nothing invented.
  let items = [
    SetupRepoItem(url: "https://github.com/fakeorg/fake-api", reason: "", localPath: "/home/o/code/fake-api", suggested: true, checked: true),
    SetupRepoItem(url: "https://github.com/fakeorg/fake-web", reason: "", localPath: "/home/o/code/fake-web", suggested: false, checked: false),
    SetupRepoItem(url: "https://github.com/fakeorg/team-lib", reason: "", localPath: nil, suggested: true, checked: true),
    SetupRepoItem(url: "https://github.com/fakeorg/fake-cli", reason: "", localPath: "relative/path", suggested: true, checked: true),
    SetupRepoItem(url: "https://github.com/fakeorg/fake-api2", reason: "", localPath: "/home/o/code/fake-api", suggested: true, checked: true),
  ]
  let found = SetupPreset.prefill(items, typed: "fakeorg/extra\nhttps://github.com/fakeorg/fake-api", home: "/home/o")
  check("setup preset: review repos are the repos 시작 sends (ticked, then typed, each once) as owner/repo",
    found.repos == ["fakeorg/fake-api", "fakeorg/team-lib", "fakeorg/fake-cli", "fakeorg/fake-api2", "fakeorg/extra"])
  check("setup preset: work projects are the ticked repos' folders on this Mac (~/…, each once with its repos; none for a typed repo or an odd path)",
    found.projects == [SetupFolder(dir: "~/code/fake-api", slugs: ["fakeorg/fake-api", "fakeorg/fake-api2"])]
      && SetupPreset.prefill([], typed: "", home: "/home/o") == ([], []))
  check("setup preset: a project per folder, with the configured repos found there by slug (none guessed)",
    canonical(SetupPreset.projects(found.projects + [SetupFolder(dir: "/x/fake-api", slugs: ["fakeorg/other"])], configRepos: [["name": "api", "slug": "FakeOrg/Fake-API"]]))
      == canonical([["name": "fake-api", "dirs": ["~/code/fake-api"], "repos": ["api"]], ["name": "fake-api 2", "dirs": ["/x/fake-api"]]]))

  // What 시작 writes: every preset value, the switches as left, the lists; the 지식 폴더 only when its folder passes.
  var mine = SetupPreset()
  mine.kind = .best
  mine.set("poll.daySec", 600)  // above 최고 품질's 낮 최대 간격 (240)
  mine.sessionMemory = true
  mine.hubCollect = true
  let written = mine.values(repos: ["fakeorg/fake-api"], projects: [SetupFolder(dir: "~/code/fake-api", slugs: ["fakeorg/fake-api"])], hubUsable: true)
  func at(_ vs: [PresetSetting], _ id: String) -> String { canonical(vs.first { $0.id == id }?.value) }
  check("setup preset: every row written (the switches as left, 낮 최대 간격 raised to 낮 간격), then the two lists",
    written.count == Presets.rows.count + 2 && at(written, "poll.daySec") == canonical(600) && at(written, "poll.dayMaxSec") == canonical(600)
      && at(written, "sessionMemory.enabled") == canonical(true) && at(written, "hub.collect.recaps") == canonical(true)
      && at(written, "review.autoApprove") == canonical(false) && at(written, "answer.model") == canonical("opus")
      && at(written, "review.repos") == canonical(["fakeorg/fake-api"]) && at(written, "projects") == canonical([["name": "fake-api", "dirs": ["~/code/fake-api"]]]))
  check("setup preset: no 지식 폴더 values when its default folder would be refused",
    !SetupPreset().values(repos: [], projects: [], hubUsable: false).contains { $0.path.first == "hub" })

  // 시작 end to end, against fakes: init, then the preset into the config init made, then the typed token.
  let made: [String: Any] = [
    "principal": ["name": "홍길동", "role": "", "roleShort": "", "pronoun": "they", "patterns": [Any]()], "slack": ["workspaceUrl": ""],
    "watcher": ["enabled": false], "persona": ["learnVoice": true], "repos": [Any](), "answer": [String: Any](),
    "trigger": ["channels": ["C0FAKECHAN1"], "channelNames": [String: Any](), "questionChannels": [Any](), "dms": true, "postMode": "shadow", "markPosts": true, "maxRepliesPerThread": 3],
    "knowledge": ["channels": ["C0FAKECHAN1"], "ownerProfileFiles": ["/d/profile/owner-preferences.md"]], "review": ["enabled": false],
  ]
  let madeData = (try? JSONSerialization.data(withJSONObject: made, options: [.sortedKeys])) ?? Data()
  /// init made `made` from the one channel, on as a new one.
  let madeChannel = SetupChannelItem(id: "C0FAKECHAN1", name: "fake-dev", reason: "", link: nil, suggested: true, on: .new)
  func start(
    _ preset: SetupPreset, hub: Bool = true, config: Data? = madeData, channels: [SetupChannelItem] = [madeChannel],
    reply: @escaping ([String: Any]) -> [String: Any] = { _ in ["ok": true] }
  )
    -> (SetupModel, [[String: Any]])
  {
    let s = SetupModel()
    s.io.addsLoginItem = false
    s.io.hubUsable = { _ in hub }
    s.io.readConfig = { config }
    var sent: [[String: Any]] = []
    s.io.send = { op, done in
      sent.append(op)
      done(reply(op))
    }
    s.name = "홍길동"
    s.slackId = "U0FAKEUSER1"
    s.token = "made-up-token-for-the-selftest-only"
    s.repoItems = items
    s.repos = "fakeorg/extra"
    s.channelItems = channels
    s.preset = preset
    s.start()
    return (s, sent)
  }
  func changes(_ op: [String: Any]?) -> [String: String] {
    Dictionary(((op?["changes"] as? [[String: Any]]) ?? []).map { (($0["path"] as? [String] ?? []).joined(separator: "."), canonical($0["value"])) }) { a, _ in a }
  }
  let (plain, sentPlain) = start(SetupPreset())
  let ops = sentPlain.map { $0["kind"] as? String ?? "" }
  let plainChanges = changes(sentPlain.count > 1 ? sentPlain[1] : nil)
  let confirmed = Set((sentPlain.count > 1 ? sentPlain[1]["confirmedPaths"] as? [String] : nil) ?? [])
  check("시작: init, then 추천 as one config patch on the config init made (its sha), then the token",
    ops == ["init", "config", "secret"] && sentPlain[1]["baseSha"] as? String == sha256Hex(madeData) && plain.presetError == nil && !plain.active
      && plain.busy == nil && !setupInProgress)
  check("시작: every 추천 value is in it, the switches off, the lists from setup",
    Presets.rows.allSatisfy { plainChanges[$0.id] == canonical($0.value(.recommended).json) }
      && plainChanges["review.repos"] == canonical(["fakeorg/fake-api", "fakeorg/team-lib", "fakeorg/fake-cli", "fakeorg/fake-api2", "fakeorg/extra"])
      && plainChanges["projects"] == canonical([["name": "fake-api", "dirs": [Hub.tilde("/home/o/code/fake-api", home: AppPaths.home)]]])
      && plainChanges.count == Presets.rows.count + 2)
  check("시작: each path it sets confirmed, with the blocks the file does not have yet",
    plainChanges.keys.allSatisfy(confirmed.contains) && ["poll", "knowledge.chatDecisions", "sessionMemory", "hub", "projects"].allSatisfy(confirmed.contains)
      && !confirmed.contains("answer") && !confirmed.contains("review"))
  let (_, sentMine) = start(mine)
  let mineChanges = changes(sentMine.count > 1 ? sentMine[1] : nil)
  check("시작: another preset, the card's changes and the switches the owner turned on are what is sent",
    sentMine.count == 3 && mineChanges["answer.deepEffort"] == canonical("xhigh") && mineChanges["poll.daySec"] == canonical(600)
      && mineChanges["poll.dayMaxSec"] == canonical(600) && mineChanges["sessionMemory.enabled"] == canonical(true)
      && mineChanges["hub.collect.memory"] == canonical(true) && mineChanges["review.ownerAutoPost"] == canonical(false))
  let (_, sentNoHub) = start(SetupPreset(), hub: false)
  check("시작: the 지식 폴더 left out when its default folder would be refused (the rest still sent)",
    sentNoHub.count == 3 && !changes(sentNoHub[1]).keys.contains { $0.hasPrefix("hub.") } && changes(sentNoHub[1])["answer.model"] == canonical("opus"))
  let (hubRefused, sentHubRefused) = start(SetupPreset(), reply: { op in
    let setsHub = (op["changes"] as? [[String: Any]])?.contains { ($0["path"] as? [String])?.first == "hub" } == true
    return op["kind"] as? String == "config" && setsHub ? ["ok": false, "error": "경로에 링크가 있거나 실제 폴더 이름과 달라요"] : ["ok": true]
  })
  check("시작: refused by the save tool's 지식 폴더 rules, the rest goes once more without them",
    sentHubRefused.map { $0["kind"] as? String ?? "" } == ["init", "config", "config", "secret"]
      && !changes(sentHubRefused[2]).keys.contains { $0.hasPrefix("hub.") } && changes(sentHubRefused[2])["answer.model"] == canonical("opus")
      && hubRefused.presetError == nil && !hubRefused.active)
  let (failed, sentFailed) = start(SetupPreset(), reply: { $0["kind"] as? String == "config" ? ["ok": false, "error": "설정 검사 실패"] : ["ok": true] })
  check("시작: a preset save that fails (with and without the 지식 폴더) still ends setup, the token saved, and is said",
    sentFailed.map { $0["kind"] as? String ?? "" } == ["init", "config", "config", "secret"] && failed.presetError == "설정 검사 실패" && !failed.active)
  let (unread, sentUnread) = start(SetupPreset(), config: nil)
  check("시작: an unreadable config sends no preset and setup still ends",
    sentUnread.map { $0["kind"] as? String ?? "" } == ["init", "secret"] && unread.presetError != nil && !unread.active)
  let (asked, _) = start(SetupPreset(), reply: { $0["kind"] as? String == "config" ? ["ok": false, "needsConfirm": ["hub"], "error": "확인이 필요한 항목"] : ["ok": true] })
  check("시작: the save tool asking for a confirm is a failure, never a prompt during setup", asked.presetError?.contains("hub") == true && !asked.active)

  // The channels' switches init cannot take (Channels.swift): in the same patch, only where they differ from what init made.
  var asking = madeChannel
  asking.on.set(.question, true)
  let quiet = SetupChannelItem(id: "C0FAKECHAN2", name: "fake-ops", reason: "", link: nil, suggested: false, on: ChannelSwitches(call: true, question: false, decisions: false))
  // What init makes of those two: both in trigger.channels and in knowledge.channels.
  var madeTwo = made
  setJSON(&madeTwo, ["trigger", "channels"], ["C0FAKECHAN1", "C0FAKECHAN2"])
  setJSON(&madeTwo, ["knowledge", "channels"], ["C0FAKECHAN1", "C0FAKECHAN2"])
  let madeTwoData = (try? JSONSerialization.data(withJSONObject: madeTwo, options: [.sortedKeys])) ?? Data()
  let (_, sentChannels) = start(SetupPreset(), config: madeTwoData, channels: [asking, quiet])
  let initChannels = sentChannels.first?["channels"]
  let channelChanges = changes(sentChannels.count > 1 ? sentChannels[1] : nil)
  let channelConfirmed = Set((sentChannels.count > 1 ? sentChannels[1]["confirmedPaths"] as? [String] : nil) ?? [])
  check("시작 › 채널: init gets the channels with 부르면 답해요 on as {id, name}; the patch sets 질문 and 결정 as switched, confirmed",
    canonical(initChannels) == canonical([["id": "C0FAKECHAN1", "name": "fake-dev"], ["id": "C0FAKECHAN2", "name": "fake-ops"]])
      && channelChanges["trigger.questionChannels"] == canonical(["C0FAKECHAN1"]) && channelChanges["knowledge.channels"] == canonical(["C0FAKECHAN1"])
      && channelChanges.count == Presets.rows.count + 4 && channelConfirmed.contains("trigger.questionChannels") && channelConfirmed.contains("knowledge.channels"))
  let (channelsHubRefused, sentChannelsHub) = start(SetupPreset(), config: madeTwoData, channels: [asking, quiet], reply: { op in
    let setsHub = (op["changes"] as? [[String: Any]])?.contains { ($0["path"] as? [String])?.first == "hub" } == true
    return op["kind"] as? String == "config" && setsHub ? ["ok": false, "error": "경로에 링크가 있거나 실제 폴더 이름과 달라요"] : ["ok": true]
  })
  check("시작 › 채널: sent again without the 지식 폴더, the patch still carries the channels",
    sentChannelsHub.count == 4 && changes(sentChannelsHub[2])["knowledge.channels"] == canonical(["C0FAKECHAN1"])
      && changes(sentChannelsHub[2])["trigger.questionChannels"] == canonical(["C0FAKECHAN1"]) && channelsHubRefused.presetError == nil)
  let (channelsFailed, _) = start(SetupPreset(), config: madeTwoData, channels: [asking, quiet], reply: { $0["kind"] as? String == "config" ? ["ok": false, "error": "설정 검사 실패"] : ["ok": true] })
  let (plainFailed, _) = start(SetupPreset(), reply: { $0["kind"] as? String == "config" ? ["ok": false, "error": "설정 검사 실패"] : ["ok": true] })
  check("시작 › 채널: a patch that fails says the channels' choices were not saved (결정 then in every channel); not when there were none",
    channelsFailed.presetError?.contains("설정 › 채널") == true && plainFailed.presetError == "설정 검사 실패")
}
#endif
