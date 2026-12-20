// 처음 설정 가이드 (private/knowledge-hub/PLAN.md §3.4, owner decision 7): after setup, and at the first launch of a build
// that already has a config, until it is finished; 설정 › 안내 › 처음 설정 다시 보기 opens it again. Steps: 환영 → 알림
// 감시 권한 → Claude Code 훅 → 지식 폴더 → 작업 프로젝트 → 자료 넣기 → 완료. Each shows its live state and can be skipped;
// where the owner got to is kept in the app's own preferences, per data root (UI state, not the bot's). Every change
// goes through the paths 설정 uses (the save tool's config and claude-hooks ops) after the owner saw exactly what
// changes. Test runs and snapshots never show it on their own and never read the real ~/.claude.

import AppKit
import SwiftUI

enum OnboardingStep: String, CaseIterable, Identifiable {
  case welcome, watcher, hooks, hub, projects, docs, done
  var id: String { rawValue }
  var title: String {
    switch self {
    case .welcome: return "환영"
    case .watcher: return "알림 감시 권한"
    case .hooks: return "Claude Code 훅"
    case .hub: return "지식 폴더"
    case .projects: return "작업 프로젝트"
    case .docs: return "자료 넣기"
    case .done: return "완료"
    }
  }
  var icon: String {
    switch self {
    case .welcome: return "hand.wave"
    case .watcher: return "lock.shield"
    case .hooks: return "link"
    case .hub: return "folder"
    case .projects: return "hammer"
    case .docs: return "tray.and.arrow.down"
    case .done: return "flag.checkered"
    }
  }
  /// What a step is for, in a line: its card's header, and the welcome's list of the steps (title · about, as it always
  /// read).
  var about: String {
    switch self {
    case .welcome: return "이 안내에서 하는 일"
    case .watcher: return "Slack 알림이 뜨면 바로 확인하도록"
    case .hooks: return "작업 세션을 기록하고, 작업할 때 지식 폴더를 알려 주도록"
    case .hub: return "프로젝트별 결정·작업 기록·문서 요약을 모을 곳"
    case .projects: return "기록하고 모을 프로젝트 고르기"
    case .docs: return "설계 문서와 회의록을 넣는 법"
    case .done: return "지금까지 한 것과 남은 것"
    }
  }
  /// The steps that change something, and so can be skipped.
  var skippable: Bool { [.watcher, .hooks, .hub, .projects].contains(self) }
}

/// Where the owner got to (UserDefaults, keyed by data root).
struct OnboardingProgress: Equatable {
  var step = OnboardingStep.welcome
  var skipped: Set<OnboardingStep> = []
  /// 완료 pressed: never shown on its own again.
  var finished = false
  /// Shown at least once (its first showing opens the window even at login).
  var seen = false

  init() {}

  /// Read leniently: anything odd starts from the beginning.
  init(_ d: [String: Any]?) {
    guard let d else { return }
    step = (d["step"] as? String).flatMap(OnboardingStep.init(rawValue:)) ?? .welcome
    skipped = Set(((d["skipped"] as? [Any]) ?? []).compactMap { ($0 as? String).flatMap(OnboardingStep.init(rawValue:)) }.filter(\.skippable))
    finished = d["finished"] as? Bool ?? false
    seen = d["seen"] as? Bool ?? false
  }

  var dict: [String: Any] { ["step": step.rawValue, "skipped": skipped.map(\.rawValue).sorted(), "finished": finished, "seen": seen] }
}

/// What the steps' live states are made of.
struct OnboardingFacts: Equatable {
  /// The 상태 page's 알림 감시 level; nil: this install runs no watcher, or 즉시 깨우기 is off.
  var watcher: Level?
  var hooksInstalled: Bool?
  var hubOn = false
  var projects = 0
  var docs = 0
}

enum StepMark: Equatable { case done, todo, skipped, none }

/// The guide's rules, pure (--selftest).
enum OnboardingFlow {
  /// Shown by itself: a config, setup over, not a translocated copy, not a test run or snapshot, not finished, not put
  /// away (나중에) in this run.
  static func shouldShow(configExists: Bool, needsSetup: Bool, translocated: Bool, testRun: Bool, finished: Bool, dismissed: Bool) -> Bool {
    configExists && !needsSetup && !translocated && !testRun && !finished && !dismissed
  }

  /// Its first showing opens the dashboard even when the app started at login (menu bar only otherwise).
  static func opensWindow(shouldShow: Bool, seen: Bool) -> Bool { shouldShow && !seen }

  static func next(_ s: OnboardingStep) -> OnboardingStep {
    let all = OnboardingStep.allCases
    return all[min((all.firstIndex(of: s) ?? 0) + 1, all.count - 1)]
  }

  static func previous(_ s: OnboardingStep) -> OnboardingStep {
    let all = OnboardingStep.allCases
    return all[max((all.firstIndex(of: s) ?? 0) - 1, 0)]
  }

  /// 다음 (skip: false) or 건너뛰기 (skip: true) on the current step: a skip is remembered (only on a step that changes
  /// something), 다음 forgets an earlier skip, and 다음 on the last step finishes.
  static func advanced(_ p: OnboardingProgress, skip: Bool) -> OnboardingProgress {
    var q = p
    if skip && p.step.skippable { q.skipped.insert(p.step) } else { q.skipped.remove(p.step) }
    if p.step == .done { q.finished = true } else { q.step = next(p.step) }
    return q
  }

  /// A step's mark in the list: done by its live state, else skipped or still to do; none for steps without a state (or
  /// not for this install: no watcher).
  static func mark(_ s: OnboardingStep, _ p: OnboardingProgress, _ f: OnboardingFacts) -> StepMark {
    let done: Bool?
    switch s {
    case .welcome, .done: return .none
    case .docs: return f.docs > 0 ? .done : .none
    case .watcher: done = f.watcher.map { $0 == .ok }
    case .hooks: done = f.hooksInstalled == true
    case .hub: done = f.hubOn
    case .projects: done = f.projects > 0
    }
    guard let done else { return .none }
    if done { return .done }
    return p.skipped.contains(s) ? .skipped : .todo
  }

  /// A step's badge on the strip and on its card (SetupLook), against the step in hand: done ✓ and skipped – wherever
  /// they are; still to do ! once passed (the number while ahead: not done yet is not a failure); the step in hand,
  /// when it has neither, ringed with its number.
  static func look(_ m: StepMark, _ s: OnboardingStep, current: OnboardingStep) -> SetupMark {
    let all = OnboardingStep.allCases
    let at = all.firstIndex(of: s) ?? 0, here = all.firstIndex(of: current) ?? 0
    switch m {
    case .done: return .done
    case .skipped: return .skipped
    case .todo, .none: return at == here ? .current : at < here && m == .todo ? .attention : .upcoming
    }
  }

  /// The steps the welcome lists (all but itself and 완료).
  static let listed: [OnboardingStep] = [.watcher, .hooks, .hub, .projects, .docs]

  static func markText(_ m: StepMark) -> String {
    switch m {
    case .done: return "완료"
    case .skipped: return "건너뜀"
    case .todo: return "아직"
    case .none: return ""
    }
  }
}

// MARK: - Model

@MainActor
final class OnboardingModel: ObservableObject {
  @Published private(set) var progress: OnboardingProgress
  private let key: String
  /// Test runs and snapshots keep nothing.
  private let persist: Bool

  // 지식 폴더: the location looked at (nil: the config's, else the default) and the last outcome.
  @Published var hubDir: String?
  @Published var hubNote: (String, Level)?
  @Published private(set) var hubSaving = false

  // 작업 프로젝트: ~/.claude/projects resolved (nil: not looked yet), and the list being edited (nil: the config's).
  @Published private(set) var scanned: [ClaudeProjectFolder]?
  @Published private(set) var unresolved = 0
  @Published private(set) var scanning = false
  @Published var picked: [String]?
  @Published var projectsNote: (String, Level)?
  @Published private(set) var projectsSaving = false

  init(dataRoot: String = AppPaths.dataRoot) {
    key = "SlackMeOnboarding " + dataRoot
    persist = !Env.isTestRun() && !Env.snapshot
    progress = OnboardingProgress(persist ? UserDefaults.standard.dictionary(forKey: key) : nil)
  }

  private func save() { if persist { UserDefaults.standard.set(progress.dict, forKey: key) } }

  func go(_ s: OnboardingStep) {
    progress.step = s
    save()
  }

  func next(skip: Bool) {
    progress = OnboardingFlow.advanced(progress, skip: skip)
    save()
  }

  func back() { go(OnboardingFlow.previous(progress.step)) }

  func markSeen() {
    guard !progress.seen else { return }
    progress.seen = true
    save()
  }

  /// 처음 설정 다시 보기: from the start; what was done or skipped stays marked.
  func restart() { go(.welcome) }

  #if SLACKME_SELFTEST
  /// `--snapshot … --onboarding <step>`: that step, nothing kept (and the projects of SLACKME_TEST_CLAUDE_PROJECTS only).
  /// SLACKME_TEST_ONBOARDING_SKIPPED (steps, comma-separated) and SLACKME_TEST_ONBOARDING_PICK (folders) draw made-up
  /// skips and an edited project list.
  func showForSnapshot(_ s: OnboardingStep) {
    progress.step = s
    if let k = Env.test("ONBOARDING_SKIPPED") {
      progress.skipped = Set(k.split(separator: ",").compactMap { OnboardingStep(rawValue: String($0)) }.filter(\.skippable))
    }
    if s == .projects, let dir = Env.test("CLAUDE_PROJECTS") {
      let r = ClaudeProjects.scan(dir: dir, dataRoot: AppPaths.dataRoot, home: AppPaths.home)
      scanned = r.folders
      unresolved = r.unresolved
    }
    if let k = Env.test("ONBOARDING_PICK") { picked = k.split(separator: ",").map(String.init) }
  }
  #endif

  func facts(_ m: DashboardModel, _ s: SettingsModel) -> OnboardingFacts {
    var f = OnboardingFacts()
    let w = AppPaths.watcherSpec()
    f.watcher = w == nil || w?.enabled == false ? nil : m.row("watcher")?.level
    f.hooksInstalled = s.hooks?.installed
    f.hubOn = s.savedHubRoot != nil
    f.projects = WorkProjects.current().count
    f.docs = m.files.docs.count
    return f
  }

  // MARK: 지식 폴더

  func hubDir(_ s: SettingsModel) -> String { hubDir ?? (jsonGet(s.original, ["hub", "dir"]) as? String) ?? Hub.defaultDir }

  func chooseHub(_ s: SettingsModel) {
    guard let d = chooseHubFolder(current: hubDir(s)) else { return }
    hubDir = d
    hubNote = nil
  }

  /// Turns the folder on at the location shown, after a confirm that names it (and what it means); the save tool checks
  /// the location again and may refuse it or add a caution.
  func saveHub(_ s: SettingsModel) {
    guard !hubSaving, let dirField = s.field("hub.dir"), let onField = s.field("hub.enabled") else { return }
    let dir = hubDir(s)
    let verdict = s.hubCheck(dir, projects: configured(s))
    guard verdict.usable else { return hubNote = (verdict.message ?? "쓸 수 없는 위치예요", .bad) }
    let wasOn = jsonGet(s.original, ["hub", "enabled"]) as? Bool == true
    let oldDir = jsonGet(s.original, ["hub", "dir"]) as? String ?? Hub.defaultDir
    let moving = wasOn && Hub.root(dir: oldDir, home: AppPaths.home) != Hub.root(dir: dir, home: AppPaths.home)
    NSApp.activate(ignoringOtherApps: true)
    let a = NSAlert()
    a.messageText = moving ? "지식 폴더 위치를 바꿀까요?" : "지식 폴더를 켤까요?"
    var text = "위치: \(dir)\n\n봇이 작업 프로젝트마다 결정·작업 기록·설계 문서와 회의록 요약·이어가기 메모를 이 폴더에 모아요. Claude Code로 작업할 때 이 폴더를 참고해요. 직접 넣은 파일은 코드 작업에서만 써요 · Slack 답변에는 봇이 정리한 것만 들어가요. 비밀값이나 비공개어가 든 파일은 넣지 않아요."
    if case .warn(let m) = verdict { text += "\n\n주의: \(m)" }
    if moving { text += "\n\n예전 폴더(\(oldDir))는 그대로 남아요." }
    a.informativeText = text + "\n\n저장하면 봇이 쉴 때 다시 시작하며 적용해요. 이전 설정은 state/edits/에 남아요."
    a.addButton(withTitle: moving ? "바꾸기" : "켜기")
    a.addButton(withTitle: "취소")
    guard a.runModal() == .alertFirstButtonReturn else { return }
    hubSaving = true
    hubNote = nil
    s.saveFields([(dirField, dir), (onField, true)], confirmedByCaller: true) { [weak self] reply in
      guard let self else { return }
      self.hubSaving = false
      if reply["ok"] as? Bool == true {
        self.hubDir = nil
        let warnings = (reply["warnings"] as? [String]) ?? []
        self.hubNote = warnings.isEmpty ? ("켰어요 · 봇이 쉴 때 다시 시작하며 처음 정리해요", .ok) : (warnings.joined(separator: " · "), .warn)
      } else if reply["cancelled"] as? Bool == true {
        self.hubNote = ("저장 안 함", .warn)
      } else if reply["conflict"] as? Bool == true {
        self.hubNote = ("설정 파일이 바뀌어 새로 불러왔어요 · 다시 눌러 주세요", .warn)
      } else {
        self.hubNote = ((reply["error"] as? String) ?? "저장하지 못했어요", .bad)
      }
    }
  }

  // MARK: 작업 프로젝트

  /// ~/.claude/projects, off the main thread. A test run reads only SLACKME_TEST_CLAUDE_PROJECTS, never the real folder.
  func scan() {
    guard !scanning else { return }
    let dir: String
    if let t = Env.test("CLAUDE_PROJECTS") {
      dir = t
    } else if Env.isTestRun() || Env.snapshot {
      scanned = scanned ?? []
      return
    } else {
      dir = AppPaths.home + "/.claude/projects"
    }
    scanning = true
    let data = AppPaths.dataRoot, home = AppPaths.home
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let r = ClaudeProjects.scan(dir: dir, dataRoot: data, home: home)
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          self?.scanned = r.folders
          self?.unresolved = r.unresolved
          self?.scanning = false
        }
      }
    }
  }

  /// The work folders as saved (every project's, then the older knowledge.chatDecisions.projects; as written, order kept).
  func configured(_ s: SettingsModel) -> [String] { s.savedProjectRoots }

  func current(_ s: SettingsModel) -> [String] { picked ?? configured(s) }

  static func same(_ entry: String, _ path: String) -> Bool { Hub.normalize(Hub.expandHome(entry, home: AppPaths.home)) == Hub.normalize(path) }

  func isPicked(_ path: String, _ s: SettingsModel) -> Bool { current(s).contains { OnboardingModel.same($0, path) } }

  /// Adds or takes out one folder; what the config already lists keeps its spelling and place.
  func toggle(_ path: String, _ s: SettingsModel) {
    var list = current(s)
    if let i = list.firstIndex(where: { OnboardingModel.same($0, path) }) { list.remove(at: i) } else { list.append(Hub.tilde(path, home: AppPaths.home)) }
    picked = list
    projectsNote = nil
  }

  /// Saves the list after a confirm that names every folder added and taken out: an added folder becomes a project of
  /// its own (설정 › 프로젝트), a removed one leaves every project and the older knowledge.chatDecisions.projects.
  func saveProjects(_ s: SettingsModel) {
    guard !projectsSaving, let field = s.field(ProjectRules.fieldId) else { return }
    let before = configured(s), after = current(s)
    let added = after.filter { a in !before.contains { OnboardingModel.same($0, Hub.normalize(Hub.expandHome(a, home: AppPaths.home))) } }
    let removed = before.filter { b in !after.contains { OnboardingModel.same($0, Hub.normalize(Hub.expandHome(b, home: AppPaths.home))) } }
    guard !added.isEmpty || !removed.isEmpty else { return projectsNote = ("바뀐 게 없어요", .ok) }
    let plan = ProjectRules.withFolders(
      saved: jsonGet(s.original, ["projects"]), old: jsonGet(s.original, ProjectRules.oldRoots), adding: added, removing: removed
    ) { OnboardingModel.same($0, Hub.normalize(Hub.expandHome($1, home: AppPaths.home))) }
    NSApp.activate(ignoringOtherApps: true)
    let a = NSAlert()
    a.messageText = "작업 프로젝트를 바꿀까요?"
    var lines: [String] = []
    if !added.isEmpty {
      lines.append("넣을 폴더 · 폴더마다 프로젝트를 하나 만들어요(설정 › 프로젝트에서 레포·채널·팀원을 더해요)\n"
        + zip(added, plan.created).map { "  • \($0.0) → 프로젝트 \($0.1)" }.joined(separator: "\n"))
    }
    if !removed.isEmpty { lines.append("뺄 폴더 · 그 폴더를 가진 프로젝트에서 빼요\n" + removed.map { "  • \($0)" }.joined(separator: "\n")) }
    var tail = "이 폴더 아래의 Claude Code 세션만 작업 기록과 지식 폴더에 들어가요."
    if !removed.isEmpty { tail += " 뺀 프로젝트는 지식 폴더에서 봇이 만든 파일을 지워요." }
    a.informativeText = lines.joined(separator: "\n\n") + "\n\n\(tail)\n\n저장하면 봇이 쉴 때 다시 시작하며 적용해요. 이전 설정은 state/edits/에 남아요."
    a.addButton(withTitle: "저장")
    a.addButton(withTitle: "취소")
    guard a.runModal() == .alertFirstButtonReturn else { return }
    projectsSaving = true
    projectsNote = nil
    var values: [(field: Field, value: Any)] = [(field, WorkProject.json(plan.projects))]
    if let old = plan.old { values.append((Field(path: ProjectRules.oldRoots, label: "예전 작업 폴더", kind: .list), old)) }
    s.saveFields(values, confirmedByCaller: true) { [weak self] reply in
      guard let self else { return }
      self.projectsSaving = false
      if reply["ok"] as? Bool == true {
        self.picked = nil
        self.projectsNote = ("저장했어요 · 봇이 쉴 때 다시 시작하며 적용해요", .ok)
      } else if reply["cancelled"] as? Bool == true {
        self.projectsNote = ("저장 안 함", .warn)
      } else if reply["conflict"] as? Bool == true {
        self.projectsNote = ("설정 파일이 바뀌어 새로 불러왔어요 · 다시 저장해 주세요", .warn)
      } else {
        self.projectsNote = ((reply["error"] as? String) ?? "저장하지 못했어요", .bad)
      }
    }
  }
}

// MARK: - Views

/// The whole window while the guide is open, in 시작하기's look (SetupInk's tokens, SetupLook's pieces): the title and
/// the steps' strip (each step a click away), the step in hand as a numbered card, then 이전 · 건너뛰기 · 다음.
struct OnboardingPage: View {
  @ObservedObject var m: DashboardModel
  @ObservedObject var o: OnboardingModel
  @ObservedObject var s: SettingsModel
  var snapshot = false

  var body: some View { SetupThemed { OnboardingScreen(m: m, o: o, s: s, snapshot: snapshot) } }
}

private struct OnboardingScreen: View {
  @Environment(\.palette) var p
  @Environment(\.ink) var ink
  @ObservedObject var m: DashboardModel
  @ObservedObject var o: OnboardingModel
  @ObservedObject var s: SettingsModel
  let snapshot: Bool

  var body: some View {
    Group {
      if snapshot {
        form.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).background(p.appShell)
      } else {
        ScrollView { form }
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
          .background(p.appShell)
      }
    }
    .onAppear {
      guard !snapshot else { return }
      o.markSeen()
      s.refreshHooks()
    }
  }

  var form: some View {
    let f = o.facts(m, s)
    let step = o.progress.step
    let mark = OnboardingFlow.mark(step, o.progress, f)
    let at = OnboardingStep.allCases.firstIndex(of: step) ?? 0
    return VStack(alignment: .leading, spacing: 30) {
      hero(f, step: step, at: at)
      SetupStep(number: at + 1, title: step.title, about: step.about, mark: OnboardingFlow.look(mark, step, current: step), railGap: nil) {
        if step.skippable && mark != .none { MarkChip(mark: mark) }
      } content: {
        SetupCard { content(step, f) }
      }
      footer(step, mark)
    }
    .frame(maxWidth: 820, alignment: .leading)
    .padding(.horizontal, 32).padding(.top, 44).padding(.bottom, 52)
    .frame(maxWidth: .infinity)
    .foregroundStyle(p.fg)
  }

  func hero(_ f: OnboardingFacts, step: OnboardingStep, at: Int) -> some View {
    VStack(alignment: .leading, spacing: 22) {
      HStack(alignment: .center, spacing: 14) {
        IconView(size: 52).padding(-5.2)  // the app's own icon, as on 시작하기
        VStack(alignment: .leading, spacing: 5) {
          Text("\(AppInfo.name) 준비하기").font(SetupType.hero).foregroundStyle(ink.strong)
          Text("봇이 더 잘 돕도록 이 맥에서 몇 가지를 켜요 · 닫아도 진행한 곳은 남아요")
            .font(TS.label).foregroundStyle(p.mutedFg).fixedSize(horizontal: false, vertical: true)
        }
        Spacer(minLength: 12)
        TextButton(text: "나중에") { m.closeOnboarding() }.help("닫아도 진행한 곳은 남아요 · 다음에 앱을 열면 이어서 보여요")
      }
      SetupProgress(
        stops: OnboardingStep.allCases.enumerated().map { i, st in
          let mk = OnboardingFlow.mark(st, o.progress, f)
          let word = OnboardingFlow.markText(mk)
          return SetupStop(
            title: st.title, number: i + 1, mark: OnboardingFlow.look(mk, st, current: step), here: st == step, lit: i < at,
            help: word.isEmpty ? st.title : "\(st.title) · \(word)", action: { o.go(st) })
        }
      )
      .animation(.easeOut(duration: 0.2), value: step)
    }
  }

  func footer(_ step: OnboardingStep, _ mark: StepMark) -> some View {
    HStack(spacing: 10) {
      if step != .welcome { TextButton(text: "이전", icon: "chevron.left") { o.back() } }
      Spacer()
      if step.skippable && mark != .done {
        TextButton(text: "건너뛰기") { o.next(skip: true) }.help("나중에 설정에서 할 수 있어요")
      }
      AccentButton(text: step == .welcome ? "시작" : step == .done ? "완료" : "다음", minWidth: 76) {
        if step == .done { m.finishOnboarding() } else { o.next(skip: false) }
      }
    }
    .padding(.leading, SetupMetrics.gutter)
  }

  @ViewBuilder func content(_ step: OnboardingStep, _ f: OnboardingFacts) -> some View {
    switch step {
    case .welcome: welcome(f)
    case .watcher: watcher(f)
    case .hooks: hooks
    case .hub: hub
    case .projects: projects
    case .docs: docs(f)
    case .done: done(f)
    }
  }

  // MARK: The card's pieces

  /// A part of a step's card, split from the next by a hairline.
  func part<C: View>(spacing: CGFloat = 12, @ViewBuilder _ c: () -> C) -> some View {
    VStack(alignment: .leading, spacing: spacing) { c() }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, 16).padding(.vertical, 14)
  }

  func para(_ t: String) -> some View { CodeText(text: t, font: TS.label, color: p.fg).lineSpacing(3) }

  func bullets(_ items: [String]) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      ForEach(items, id: \.self) { t in
        HStack(alignment: .firstTextBaseline, spacing: 8) {
          Text("•").font(TS.caption).foregroundStyle(p.faint)
          CodeText(text: t)
        }
      }
    }
  }

  /// Things to do in order: a small number each.
  func numbered(_ items: [String]) -> some View {
    VStack(alignment: .leading, spacing: 9) {
      ForEach(Array(items.enumerated()), id: \.offset) { i, t in
        HStack(alignment: .firstTextBaseline, spacing: 10) {
          Text("\(i + 1)").font(SetupType.number).foregroundStyle(p.mutedFg)
            .frame(width: 18, height: 18).background(p.muted, in: Circle())
          CodeText(text: t, font: TS.label, color: p.fg)
        }
      }
    }
  }

  /// A live state in a line: ✓ in the accent when fine, – when it does not apply, ! in its colour when it needs a look.
  func statusRow(_ text: String, _ level: Level, detail: String = "") -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 8) {
      Image(systemName: level == .ok ? "checkmark.circle.fill" : level == .neutral ? "minus.circle" : "exclamationmark.circle.fill")
        .font(.system(size: 13)).foregroundStyle(level == .ok ? ink.accent : p.attention(level) ?? p.faint)
      VStack(alignment: .leading, spacing: 3) {
        CodeText(text: text, font: TS.labelMedium, color: p.attention(level) ?? p.fg)
        if !detail.isEmpty { CodeText(text: detail) }
      }
    }
  }

  // MARK: The steps

  func welcome(_ f: OnboardingFacts) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      part { para("\(AppInfo.name)가 일할 준비를 몇 단계로 해요. 단계마다 지금 상태가 보이고, 건너뛰었다가 설정에서 나중에 해도 돼요.") }
      ForEach(OnboardingFlow.listed) { st in
        let mark = OnboardingFlow.mark(st, o.progress, f)
        Hairline()
        HStack(spacing: 12) {
          Image(systemName: st.icon).font(.system(size: 12)).foregroundStyle(p.mutedFg)
            .frame(width: 28, height: 28)
            .background(p.canvas, in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(p.border, lineWidth: 1))
          VStack(alignment: .leading, spacing: 2) {
            Text(st.title).font(TS.labelMedium).foregroundStyle(ink.strong)
            Text(st.about).font(TS.caption).foregroundStyle(p.mutedFg)
          }
          Spacer(minLength: 8)
          if mark != .none { MarkChip(mark: mark) }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
      }
    }
  }

  func watcher(_ f: OnboardingFacts) -> some View {
    let spec = AppPaths.watcherSpec()
    let row = m.row("watcher")
    return VStack(alignment: .leading, spacing: 0) {
      part {
        para("Slack 알림이 뜨면 봇이 바로 확인하도록, 감시 앱(\(AppInfo.watcherName))이 Slack 데스크톱 앱의 기록을 읽어요. macOS가 이걸 막아 두어서 감시 앱에 ‘전체 디스크 접근 권한’이 필요해요. 권한이 없어도 봇은 몇 분마다 Slack을 확인해요.")
      }
      Hairline()
      if spec == nil {
        part { statusRow("이 설치는 감시 앱을 돌리지 않아요 · 건너뛰어도 돼요", .neutral) }
      } else if spec?.enabled == false {
        part { statusRow("즉시 깨우기가 꺼져 있어요 · 설정 › 확인 간격에서 켤 수 있어요", .neutral) }
      } else {
        part { statusRow("알림 감시 · \(row?.value ?? "확인 중")", row?.level ?? .neutral, detail: row.map { $0.level == .ok ? "" : $0.detail } ?? "") }
        Hairline()
        part(spacing: 14) {
          numbered([
            "아래 버튼을 누르면 시스템 설정에 전체 디스크 접근 권한 목록이 열리고, 감시 앱 아이콘이 그 위에 떠요",
            "그 아이콘(\(AppInfo.watcherName))을 목록으로 끌어다 놓고 스위치를 켜 주세요",
            "몇 초 안에 위 상태가 ‘실행 중’으로 바뀌면 끝이에요",
          ])
          OutlineButton(text: "권한 설정 열기", icon: "lock.shield") { openWatcherPermission() }
        }
      }
    }
  }

  var hooks: some View {
    VStack(alignment: .leading, spacing: 0) {
      part {
        para("Claude Code가 세션을 끝내거나 대화를 압축할 때 봇에 알려 작업 기록을 남기고(SessionEnd·PreCompact), 작업 프로젝트에서 세션을 시작하면 지식 폴더 위치를 한 줄로 알려 줘요(SessionStart).")
        bullets([
          "~/.claude/settings.json에 봇의 항목만 넣어요 · 다른 훅과 설정은 그대로예요",
          "넣기 전에 넣을 항목을 그대로 보여 주고 물어봐요",
          "설정 › 작업 기록에서 언제든 빼거나 다시 설치할 수 있어요",
        ])
      }
      Hairline()
      part { HookControls(s: s, leading: true) }
    }
  }

  var hub: some View {
    let dir = o.hubDir(s)
    let verdict = s.hubCheck(dir, projects: o.configured(s))
    let saved = s.savedHubRoot
    let here = saved != nil && saved == Hub.root(dir: dir, home: AppPaths.home)
    return VStack(alignment: .leading, spacing: 0) {
      part {
        para("봇이 작업 프로젝트마다 결정·작업 기록·설계 문서와 회의록 요약·이어가기 메모를 한 폴더에 모아요. Claude Code로 작업할 때 이 폴더를 참고해요. 직접 넣은 파일은 코드 작업에서만 써요 · Slack 답변에는 봇이 정리한 것만 들어가요. 비밀값이나 비공개어가 든 파일은 넣지 않아요.")
      }
      Hairline()
      part(spacing: 10) {
        statusRow(saved.map { "켜져 있어요 · \(shortPath($0))" } ?? "꺼져 있어요", saved != nil ? .ok : .neutral)
        // The presets leave the owner's own notes out (Presets.swift): said here, where the folder is turned on.
        if !["memory", "dualBrain", "plans", "notes", "recaps"].contains(where: { jsonGet(s.original, ["hub", "collect", $0]) as? Bool ?? true }) {
          statusRow("내 Claude 메모·계획·노트·압축 요약은 모으지 않아요 · 설정 › 지식 폴더에서 켤 수 있어요", .neutral)
        }
      }
      Hairline()
      part(spacing: 14) {
        VStack(alignment: .leading, spacing: 8) {
          HStack(spacing: 8) {
            Text(dir).font(SetupType.monoLabel).foregroundStyle(p.fg).lineLimit(1).truncationMode(.middle)
              .padding(.horizontal, 10).frame(height: 30)
              .background(p.canvas, in: RoundedRectangle(cornerRadius: 7))
              .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(p.surfaceBorder, lineWidth: 1))
            TextButton(text: "다른 폴더 고르기…", icon: "folder") { o.chooseHub(s) }
            if dir != Hub.defaultDir { TextButton(text: "기본 위치") { o.hubDir = Hub.defaultDir } }
          }
          HubVerdict(verdict: verdict, exists: hubFolderExists(dir))
        }
        bullets(Hub.rules)
        if !here || o.hubNote != nil {
          HStack(spacing: 10) {
            if !here {
              OutlineButton(text: o.hubSaving ? "저장 중…" : saved == nil ? "이 위치로 켜기" : "이 위치로 바꾸기", icon: "checkmark") { o.saveHub(s) }
                .disabled(!verdict.usable || o.hubSaving).opacity(verdict.usable && !o.hubSaving ? 1 : 0.4)
            }
            if let n = o.hubNote { Text(n.0).font(TS.caption).foregroundStyle(p.attention(n.1) ?? p.mutedFg).fixedSize(horizontal: false, vertical: true) }
          }
        }
      }
      if s.offersHubPointer || s.hubPointerNote != nil {
        Hairline()
        part(spacing: 8) {
          HStack(spacing: 10) {
            if s.offersHubPointer { OutlineButton(text: "답변 규칙에 폴더 안내 넣기", icon: "text.badge.plus") { s.addHubPointer() } }
            if let n = s.hubPointerNote { Text(n.0).font(TS.caption).foregroundStyle(p.attention(n.1) ?? p.mutedFg) }
          }
          CodeText(text: "답변 모델이 봇이 정리한 사본(knowledge/hub)을 찾도록 AGENTS.md에 한 줄을 넣어요 (보여 주고 물어본 뒤에만)", color: p.faint)
        }
      }
    }
  }

  var projects: some View {
    let configured = o.configured(s)
    let scanned = o.scanned ?? []
    let unseen = configured.filter { c in !scanned.contains { OnboardingModel.same(c, $0.cwd) } }
    let hubRoot = s.savedHubRoot
    let changed = o.picked.map { Set($0.map { Hub.normalize(Hub.expandHome($0, home: AppPaths.home)) }) != Set(configured.map { Hub.normalize(Hub.expandHome($0, home: AppPaths.home)) }) } ?? false
    return VStack(alignment: .leading, spacing: 0) {
      part(spacing: 6) {
        para("이 맥의 Claude Code 프로젝트예요. 고른 폴더 아래의 세션만 작업 기록과 지식 폴더에 들어가요. 개인 프로젝트는 고르지 마세요.")
        Text("세션 내용은 읽지 않아요 · 프로젝트마다 가장 최근 기록의 첫 줄에서 작업 폴더 위치만 확인해요").font(TS.caption).foregroundStyle(p.faint)
          .fixedSize(horizontal: false, vertical: true)
      }
      Hairline()
      VStack(spacing: 0) {
        if o.scanning || o.scanned == nil {
          HStack(spacing: 8) {
            Spinner()
            Text("찾는 중…").font(TS.label).foregroundStyle(p.mutedFg)
          }
          .frame(maxWidth: .infinity).padding(20)
        } else if scanned.isEmpty && unseen.isEmpty {
          Text("Claude Code 프로젝트를 찾지 못했어요").font(TS.label).foregroundStyle(p.mutedFg).frame(maxWidth: .infinity).padding(20)
        }
        ForEach(Array(unseen.enumerated()), id: \.element) { n, c in
          if n > 0 { Hairline() }
          let path = Hub.normalize(Hub.expandHome(c, home: AppPaths.home))
          let there = FileManager.default.fileExists(atPath: path)
          projectRow(
            path: path, picked: o.isPicked(path, s),
            detail: there ? "목록에 있어요 · 이 맥에 세션 기록 없음" : "목록에 있어요 · 폴더 없음 (지식 폴더에는 안 들어가요)", enabled: true)
        }
        ForEach(Array(scanned.enumerated()), id: \.element.id) { n, pr in
          if n > 0 || !unseen.isEmpty { Hairline() }
          let isOn = o.isPicked(pr.cwd, s)
          let clash = hubRoot.map { Hub.under(pr.cwd, $0) || Hub.under($0, pr.cwd) } ?? false
          let detail = [pr.exists ? nil : "폴더 없음", clash ? "지식 폴더와 겹쳐요" : nil, "마지막 작업 \(ago(pr.lastActivity, now: m.now))"].compactMap { $0 }.joined(separator: " · ")
          projectRow(path: pr.cwd, picked: isOn, detail: detail, enabled: isOn || (pr.exists && !clash))
        }
      }
      if o.unresolved > 0 {
        Hairline()
        Text("작업 폴더를 확인하지 못한 프로젝트 \(o.unresolved)개는 목록에서 뺐어요").font(TS.caption).foregroundStyle(p.mutedFg)
          .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.vertical, 10)
      }
      SetupCardFoot {
        OutlineButton(text: o.projectsSaving ? "저장 중…" : "저장", icon: "checkmark") { o.saveProjects(s) }
          .disabled(!changed || o.projectsSaving).opacity(changed && !o.projectsSaving ? 1 : 0.4)
        if changed { TextButton(text: "되돌리기") { o.picked = nil } }
        if let n = o.projectsNote { Text(n.0).font(TS.caption).foregroundStyle(p.attention(n.1) ?? p.mutedFg).fixedSize(horizontal: false, vertical: true) }
      }
    }
    .onAppear { if o.scanned == nil { o.scan() } }
  }

  func projectRow(path: String, picked: Bool, detail: String, enabled: Bool) -> some View {
    Button { o.toggle(path, s) } label: {
      HStack(spacing: 12) {
        Image(systemName: picked ? "checkmark.square.fill" : "square").font(.system(size: 14)).foregroundStyle(picked ? ink.accent : p.faint)
        VStack(alignment: .leading, spacing: 2) {
          Text(shortPath(path)).font(SetupType.monoLabel).foregroundStyle(p.fg).lineLimit(1).truncationMode(.middle)
          Text(detail).font(TS.caption).foregroundStyle(p.mutedFg).lineLimit(1)
        }
        Spacer(minLength: 0)
      }
      .padding(.horizontal, 16).padding(.vertical, 10)
      .contentShape(Rectangle())
    }
    .buttonStyle(PressStyle())
    .disabled(!enabled)
    .opacity(enabled ? 1 : 0.45)
  }

  func docs(_ f: OnboardingFacts) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      part {
        para("설계 문서나 회의록을 넣으면 봇이 요약해서 그 프로젝트의 지식 폴더(docs/)에 정리해요. 결정·할 일·열린 질문을 뽑아 두어 답할 때와 작업할 때 참고해요.")
        bullets([
          "문서 › 자료 › 설계 문서·회의록에 파일을 끌어다 놓거나 글을 붙여 넣어요 (md, txt, pdf, docx, rtf, html) · Notion·Confluence 링크도 돼요",
          "제목·종류·프로젝트·날짜를 고르면 끝이에요",
          "원본은 이 맥의 state/docs에만 남고, 답변 모델은 요약만 읽어요",
          "업무 자료로 보이지 않으면 정리하지 않아요",
        ])
      }
      if f.docs > 0 {
        Hairline()
        part { statusRow("넣은 자료 \(f.docs)개", .ok) }
      }
    }
  }

  func done(_ f: OnboardingFacts) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      part { para("준비가 끝났어요. 남은 단계는 설정에서 언제든 할 수 있어요.") }
      ForEach(OnboardingStep.allCases.filter(\.skippable)) { st in
        let mark = OnboardingFlow.mark(st, o.progress, f)
        Hairline()
        HStack(spacing: 10) {
          SetupBadge(number: nil, mark: mark == .done ? .done : mark == .todo ? .attention : .skipped, size: 18)
            .opacity(mark == .none ? 0.6 : 1)
          Text(st.title).font(TS.label).foregroundStyle(p.fg).frame(width: 120, alignment: .leading)
          HStack(spacing: 5) {
            Text(mark == .none ? "해당 없음" : OnboardingFlow.markText(mark)).font(TS.caption).foregroundStyle(p.mutedFg)
            if mark == .todo || mark == .skipped { Text("· \(settingsPlace(st))").font(TS.caption).foregroundStyle(p.faint) }
          }
          Spacer(minLength: 0)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
      }
      SetupCardFoot {
        Text("이 안내는 설정 › 안내 › 처음 설정 다시 보기에서 다시 볼 수 있어요").font(TS.caption).foregroundStyle(p.mutedFg)
      }
    }
  }

  /// Where a step lives in 설정.
  func settingsPlace(_ st: OnboardingStep) -> String {
    switch st {
    case .watcher: return "설정 › 확인 간격"
    case .hooks: return "설정 › 작업 기록"
    case .hub: return "설정 › 지식 폴더"
    case .projects: return "설정 › 작업 기록 › 기록하는 프로젝트"
    default: return ""
    }
  }
}

/// 완료 · 건너뜀 · 아직 beside a step: a small pill (완료 in the accent, 아직 in the warning's colour).
private struct MarkChip: View {
  @Environment(\.palette) var p
  @Environment(\.ink) var ink
  let mark: StepMark
  var body: some View {
    let ink2: Color = mark == .done ? ink.accent : mark == .todo ? p.warning : p.mutedFg
    let wash: Color = mark == .done ? ink.accentSoft : mark == .todo ? ink.warnSoft : p.muted
    Text(OnboardingFlow.markText(mark)).font(.system(size: 11, weight: .medium)).foregroundStyle(ink2)
      .padding(.horizontal, 7).padding(.vertical, 2)
      .background(wash, in: Capsule())
  }
}

#if SLACKME_SELFTEST
/// A made-up hook state for `--snapshot … --onboarding hooks` (SLACKME_TEST_HOOKS): installed, or nothing of ours yet.
extension HooksStatus {
  static func snapshotFake(installed: Bool) -> HooksStatus {
    let state = installed ? "installed" : "none"
    var h = HooksStatus(
      sha: "fake", installed: installed, events: ["SessionEnd": state, "PreCompact": state, "SessionStart": state], old: 0, command: "",
      binary: "~/fake/slackme-guard", binaryExists: true, file: "~/.claude/settings.json", entryJSON: "{}", warnings: [])
    h.startEntryJSON = "{}"
    return h
  }
}
#endif

/// An outlined action inside a step (MenuButton's look without the menu).
struct OutlineButton: View {
  @Environment(\.palette) var p
  let text: String
  var icon: String? = nil
  let action: () -> Void
  @State private var hover = false
  var body: some View {
    Button(action: action) {
      HStack(spacing: 6) {
        if let icon { Image(systemName: icon).font(.system(size: 12)).foregroundStyle(p.mutedFg) }
        Text(text).font(TS.captionMedium).foregroundStyle(p.fg)
      }
      .padding(.horizontal, 12).frame(height: 28)
      .background(hover ? p.hover : p.surface, in: RoundedRectangle(cornerRadius: 6))
      .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(p.surfaceBorder, lineWidth: 1))
      .contentShape(Rectangle())
    }
    .buttonStyle(PressStyle())
    .onHover { hover = $0 }
  }
}

#if SLACKME_SELFTEST
// MARK: - Selftest

/// The guide's rules: when it shows, the step order, skips and resuming, the kept progress, each step's mark.
func onboardingSelftest(_ check: (String, Bool) -> Void) {
  func show(config: Bool = true, setup: Bool = false, trans: Bool = false, test: Bool = false, finished: Bool = false, dismissed: Bool = false) -> Bool {
    OnboardingFlow.shouldShow(configExists: config, needsSetup: setup, translocated: trans, testRun: test, finished: finished, dismissed: dismissed)
  }
  check("guide: shown with a config once setup is over, until finished",
    show() && !show(config: false) && !show(setup: true) && !show(finished: true))
  check("guide: never in a test run or snapshot, a translocated copy, or after 나중에 in this run", !show(test: true) && !show(trans: true) && !show(dismissed: true))
  check("guide: its first showing opens the window even at login, later ones do not",
    OnboardingFlow.opensWindow(shouldShow: true, seen: false) && !OnboardingFlow.opensWindow(shouldShow: true, seen: true)
      && !OnboardingFlow.opensWindow(shouldShow: false, seen: false))
  check("guide: the steps in order (FDA → hooks → folder → projects → docs), clamped at both ends",
    OnboardingStep.allCases.map(\.rawValue) == ["welcome", "watcher", "hooks", "hub", "projects", "docs", "done"]
      && OnboardingFlow.next(.done) == .done && OnboardingFlow.previous(.welcome) == .welcome && OnboardingFlow.previous(.hub) == .hooks)
  var pr = OnboardingProgress()
  pr = OnboardingFlow.advanced(pr, skip: true)  // welcome: nothing to skip
  check("guide: 시작 moves on, a skip on the welcome is not kept", pr.step == .watcher && pr.skipped.isEmpty)
  pr = OnboardingFlow.advanced(pr, skip: true)
  pr = OnboardingFlow.advanced(pr, skip: false)
  check("guide: 건너뛰기 is kept, 다음 is not", pr.step == .hub && pr.skipped == [.watcher])
  pr.step = .watcher
  pr = OnboardingFlow.advanced(pr, skip: false)
  check("guide: 다음 on a skipped step forgets the skip", pr.step == .hooks && pr.skipped.isEmpty)
  pr.step = .done
  pr = OnboardingFlow.advanced(pr, skip: false)
  check("guide: 완료 finishes and stays on the last step", pr.finished && pr.step == .done)
  var kept = OnboardingProgress()
  kept.step = .projects
  kept.skipped = [.hooks]
  kept.seen = true
  check("guide: progress kept and read back", OnboardingProgress(kept.dict) == kept && OnboardingProgress(kept.dict).dict["step"] as? String == "projects")
  let odd = OnboardingProgress(["step": "nope", "skipped": ["hub", "welcome", 3], "finished": "yes"])
  check("guide: odd preferences start over (unknown step, a non-skippable or non-text skip dropped)",
    odd.step == .welcome && odd.skipped == [.hub] && !odd.finished && OnboardingProgress(nil) == OnboardingProgress())

  var f = OnboardingFacts()
  f.watcher = .ok
  var skipped = OnboardingProgress()
  skipped.skipped = [.watcher, .hooks, .hub, .projects]
  check("guide marks: a working watcher is done even when skipped; a held one is skipped or to do",
    OnboardingFlow.mark(.watcher, skipped, f) == .done
      && OnboardingFlow.mark(.watcher, skipped, { var x = f; x.watcher = .warn; return x }()) == .skipped
      && OnboardingFlow.mark(.watcher, OnboardingProgress(), { var x = f; x.watcher = .bad; return x }()) == .todo)
  check("guide marks: no watcher in this install: nothing to mark",
    OnboardingFlow.mark(.watcher, OnboardingProgress(), OnboardingFacts()) == .none)
  check("guide marks: hooks, folder, projects by their live state",
    OnboardingFlow.mark(.hooks, OnboardingProgress(), { var x = f; x.hooksInstalled = true; return x }()) == .done
      && OnboardingFlow.mark(.hooks, OnboardingProgress(), f) == .todo
      && OnboardingFlow.mark(.hub, OnboardingProgress(), { var x = f; x.hubOn = true; return x }()) == .done
      && OnboardingFlow.mark(.projects, OnboardingProgress(), f) == .todo
      && OnboardingFlow.mark(.projects, OnboardingProgress(), { var x = f; x.projects = 2; return x }()) == .done)
  check("guide marks: 자료 넣기 is done once a document is in; welcome and done carry none",
    OnboardingFlow.mark(.docs, OnboardingProgress(), f) == .none && OnboardingFlow.mark(.docs, OnboardingProgress(), { var x = f; x.docs = 1; return x }()) == .done
      && OnboardingFlow.mark(.welcome, skipped, f) == .none && OnboardingFlow.markText(.skipped) == "건너뜀")
  check("guide strip: done ✓ and skipped – anywhere; still to do ! once passed, its number ahead; the step in hand ringed",
    OnboardingFlow.look(.done, .hub, current: .hub) == .done && OnboardingFlow.look(.skipped, .projects, current: .welcome) == .skipped
      && OnboardingFlow.look(.todo, .watcher, current: .hub) == .attention && OnboardingFlow.look(.todo, .hub, current: .hub) == .current
      && OnboardingFlow.look(.todo, .projects, current: .hub) == .upcoming && OnboardingFlow.look(.none, .welcome, current: .hub) == .upcoming
      && OnboardingFlow.look(.none, .done, current: .done) == .current)
  check("guide: the welcome lists the five steps in the words it always used",
    OnboardingFlow.listed.map { "\($0.title) · \($0.about)" } == [
      "알림 감시 권한 · Slack 알림이 뜨면 바로 확인하도록", "Claude Code 훅 · 작업 세션을 기록하고, 작업할 때 지식 폴더를 알려 주도록",
      "지식 폴더 · 프로젝트별 결정·작업 기록·문서 요약을 모을 곳", "작업 프로젝트 · 기록하고 모을 프로젝트 고르기", "자료 넣기 · 설계 문서와 회의록을 넣는 법",
    ])
}
#endif
