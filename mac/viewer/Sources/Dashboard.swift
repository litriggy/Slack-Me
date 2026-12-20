// The dashboard window: is the bot alive, is anything waiting on the owner, and what did it do today / 7 / 30 days.
// Layout: a 48 pt page header with tabs (사용량 · 오류), then a KPI strip, one full-width chart and one ranked table.
// Counts, statuses, channel names and PR numbers only — no message text, no people (DMs are one bucket); texts live on
// the 활동 기록 page, and people with their PR / Slack titles on 진행 현황 (Progress.swift).

import AppKit
import Charts
import SwiftUI

enum Page: String, CaseIterable, Identifiable {
  case overview = "개요"
  case activity = "활동 기록"
  case reviews = "PR 리뷰"
  /// Requests that wait on the owner's ✅, from an installed pack (titled by its packTitle when it gives one).
  case actions = "작업"
  /// Who did what and what is in progress (Progress.swift).
  case progress = "진행 현황"
  case status = "상태"
  case docs = "문서"
  case settings = "설정"
  var id: String { rawValue }
  init?(arg: String) {
    let m: [String: Page] = [
      "overview": .overview, "activity": .activity, "reviews": .reviews, "actions": .actions, "progress": .progress, "status": .status, "docs": .docs, "settings": .settings,
    ]
    guard let p = m[arg] else { return nil }
    self = p
  }
  var icon: String {
    switch self {
    case .overview: return "chart.bar"
    case .activity: return "list.bullet"
    case .reviews: return "checklist"
    case .actions: return "bolt"
    case .progress: return "person.2"
    case .status: return "waveform.path.ecg"
    case .docs: return "doc.text"
    case .settings: return "gearshape"
    }
  }
}

enum ChartMode: String, CaseIterable {
  case answers = "답변"
  case received = "받은 메시지"
  case latency = "응답 시간"
}

/// 개요's two views of the same data: what it did, and what went wrong.
enum OverviewTab: String, CaseIterable {
  case usage = "사용량"
  case errors = "오류"
}

@MainActor
final class DashboardModel: ObservableObject {
  @Published var page: Page = .overview {
    didSet { if page != .reviews { tour = nil } }  // leaving PR 리뷰 returns it to its list
  }
  /// A PR review tour shown in place of the PR 리뷰 list (nil: the list).
  @Published var tour: TourRef?
  @Published var overviewTab: OverviewTab = .usage
  @Published var range: Range = .week
  @Published var chartMode: ChartMode = .answers
  @Published var activityFilter: Filter = .all
  @Published var showSkipped = false
  @Published private(set) var refreshedAt = Env.now
  let store: Store
  let index = ActivityIndex()
  /// 문서 and 설정 keep their own state (an edit in progress survives the 3 s refresh and page switches).
  let docs = DocsModel()
  let settings = SettingsModel()
  /// The bot's own Claude (SetupClaude.swift): its status and 연결하기, shared by 시작하기, 설정 › 나 and the strip.
  let link: ClaudeLinkModel
  /// 처음 설정 (Setup.swift): the window shows it instead of the dashboard while the data root has no config, and until
  /// 시작 has saved everything.
  let setup: SetupModel
  @Published private(set) var needsSetup = false
  /// 문서 › 자료 (Imports.swift): adding and deleting imported documents.
  let imports = ImportsModel()
  /// 처음 설정 가이드 (Onboarding.swift): shown in place of the dashboard after setup and at the first launch of a build
  /// that has a config, until it is finished.
  let onboarding = OnboardingModel()
  @Published private(set) var showOnboarding = false
  /// 나중에: put away until the app's next launch.
  private var onboardingDismissed = false
  /// A shared build: whether macOS opens it at login (looked at whenever the window opens), and what the banner's
  /// button last ran into.
  @Published private(set) var loginItemOff = false
  @Published private(set) var loginItemNote: String?
  /// The bot has neither its own Claude login nor a token (SetupAssist.needsConnect): the strip offers 연결하기. Looked at
  /// for a shared build, and after a setup here; the owner's checkout shows it only in 설정.
  @Published private(set) var claudeMissing = false
  private var setupDoneHere = false
  /// The app's supervisor (nil in snapshots): applies a saved config by restarting the bot when it is idle.
  weak var supervisor: Supervisor? {
    didSet { wireSettings() }
  }
  private(set) var files = Files()
  private(set) var probe = Probe(pollerPid: nil, pollerAlive: false, watcherAlive: false, signalAuth: false)
  private var timer: Timer?
  /// applyOutsideConfig every 5 s, window open or not.
  private var configTimer: Timer?

  init(store: Store) {
    self.store = store
    let link = ClaudeLinkModel()
    self.link = link
    setup = SetupModel(link: link)
    refresh()
    wireSettings()
    // OutsideConfig's check runs for as long as the app does: the 3 s refresh stops with the window, this model does not.
    if !Env.snapshot {
      configTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in Task { @MainActor in self?.applyOutsideConfig() } }
    }
  }

  private func wireSettings() {
    let applied: () -> Void = { [weak self] in
      self?.settings.reload()
      self?.settings.markSaved()
      self?.supervisor?.restartWhenIdle("설정 저장")
    }
    docs.onConfigSaved = applied
    settings.onSaved = applied
    // The bot reads .env at its start: the same 적용 대기 → 적용됨 (and 지금 적용) as a config save.
    settings.onTokenSaved = { [weak self] in
      guard let self else { return }
      self.settings.markSaved()
      self.supervisor?.restartWhenIdle("Claude 토큰 저장")
      self.checkClaude()
    }
    // A login of the bot's own: applied the same way once the bot runs (during setup nothing runs yet).
    link.onLogin = { [weak self] in
      guard let self, !self.needsSetup else { return }
      self.settings.markSaved()
      self.supervisor?.restartWhenIdle("Claude 연결")
    }
    link.onChange = { [weak self] in self?.recomputeClaude() }
    imports.onChanged = { [weak self] in self?.refresh() }
    settings.onTutorial = { [weak self] in self?.openOnboarding() }
    setup.supervisor = supervisor
    // Setup is done once the config exists, token or not: a token that did not save is asked for here instead.
    setup.onDone = { [weak self] tokenError in
      guard let self else { return }
      self.settings.reload()
      self.docs.reload()
      if let e = tokenError { self.settings.noteToken(e) }
      self.setupDoneHere = true
      self.refresh()
      self.checkClaude()
      self.checkLoginItem()
    }
  }

  /// The strip's rule (SetupAssist.needsConnect) for a shared build and after a setup here. The bot is asked
  /// (`onboard status`) only when .env has no token: when the window opens, after a token save and after a login, never on
  /// the 3 s refresh.
  func checkClaude() {
    settings.refreshToken()
    if claudeStripShown && settings.tokenSet == false { link.refresh() }
    recomputeClaude()
  }

  private var claudeStripShown: Bool { (AppPaths.mode == .bundled || setupDoneHere) && !needsSetup && !AppPaths.translocated }

  private func recomputeClaude() { claudeMissing = claudeStripShown && SetupAssist.needsConnect(tokenSet: settings.tokenSet, link: link.state) }

  func checkLoginItem() {
    guard AppPaths.mode == .bundled, !needsSetup, !AppPaths.translocated else { return loginItemOff = false }
    loginItemOff = !loginItemEnabled()
  }

  func turnOnLoginItem() {
    loginItemNote = enableLoginItem()
    checkLoginItem()
  }

  /// 연습 모드: the running bot's own word (POST_MODE in .env beats the config), else config trigger.postMode.
  var shadowMode: Bool {
    if probe.pollerAlive, let h = files.health, h.pid == probe.pollerPid { return h.mode == "shadow" }
    return AppConfig.string(["trigger", "postMode"]) == "shadow"
  }

  func refresh() {
    needsSetup = setup.active || !FileManager.default.fileExists(atPath: configURL.path)
    index.refresh()
    files.reload()
    probe = Probe.read()
    store.reload()
    refreshedAt = Env.now
    if !showOnboarding && onboardingDue { showOnboarding = true }
  }

  /// A config saved outside the app (the owner's Claude through slackme-save, as 설정 › 팀 지식's prompt has it; an
  /// editor) is applied like the app's own save: 설정 reads it again and the bot restarts when idle (OutsideConfig).
  /// Every 5 s from the app's launch (applicationDidFinishLaunching makes this model) until it quits, window open or not.
  func applyOutsideConfig() {
    guard !needsSetup else { return }
    let path = configURL.path
    guard let data = FileManager.default.contents(atPath: path) else { return }
    let modified = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    guard OutsideConfig.changed(
      sha: sha256Hex(data), applied: settings.sha, modified: modified, now: Date(), saving: settings.saving || docs.saving || settings.tools.flow != nil || settings.tools.removing != nil,
      isObject: (try? JSONSerialization.jsonObject(with: data)) is [String: Any])
    else { return }
    AppConfig.invalidate()
    settings.reload()
    settings.markSaved()
    supervisor?.restartWhenIdle("설정이 앱 밖에서 바뀜")
  }

  /// The guide shows by itself (OnboardingFlow.shouldShow).
  var onboardingDue: Bool {
    OnboardingFlow.shouldShow(
      configExists: FileManager.default.fileExists(atPath: configURL.path), needsSetup: needsSetup, translocated: AppPaths.translocated,
      testRun: Env.isTestRun() || Env.snapshot, finished: onboarding.progress.finished, dismissed: onboardingDismissed)
  }

  /// Its first showing opens the window even when the app started at login.
  var onboardingOpensWindow: Bool { OnboardingFlow.opensWindow(shouldShow: onboardingDue, seen: onboarding.progress.seen) }

  /// 설정 › 처음 설정 다시 보기.
  func openOnboarding() {
    onboarding.restart()
    onboardingDismissed = false
    showOnboarding = true
  }

  /// 나중에: the place reached is kept; it shows again at the app's next launch.
  func closeOnboarding() {
    onboardingDismissed = true
    showOnboarding = false
  }

  /// 완료.
  func finishOnboarding() {
    onboarding.go(.done)
    onboarding.next(skip: false)
    showOnboarding = false
  }

  #if SLACKME_SELFTEST
  /// `--snapshot … --onboarding <step>`; SLACKME_TEST_HOOKS=installed|missing draws a made-up hook state (live, the save
  /// tool reports it).
  func showOnboardingForSnapshot(_ step: OnboardingStep) {
    onboarding.showForSnapshot(step)
    if let h = Env.test("HOOKS") { settings.hooks = HooksStatus.snapshotFake(installed: h == "installed") }
    showOnboarding = true
  }
  #endif

  /// Refresh every 3 s only while the window is open.
  func start() {
    refresh()
    checkClaude()
    checkLoginItem()
    timer?.invalidate()
    timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in Task { @MainActor in self?.refresh() } }
  }
  func stop() {
    timer?.invalidate()
    timer = nil
  }

  var cal: Calendar { Calendar.current }
  var now: Date { Env.now }
  var cadence: Cadence { files.health.map { Cadence($0.cfg) } ?? Cadence() }
  var win: Window { window(range, now: now, cal: cal) }
  var board: StatusBoard { statusBoard(files, probe, index.recs, now: now, cal: cal) }
  var turn: [TurnItem] { myTurn(files, cadence) }
  /// The 작업 page's name: the installed pack's own title when it gives one.
  var actionsTitle: String { files.health?.pageTitle ?? Page.actions.rawValue }
  /// A pack's own status lines, display-ready; empty when no pack reports any (its card is then not drawn).
  var packStatus: [Health.PackRow] { files.health?.packStatus ?? [] }
  func title(_ page: Page) -> String { page == .actions ? actionsTitle : page.rawValue }
  func row(_ id: String) -> StatusRow? { board.rows.first { $0.id == id } }
  var tzLabel: String { TimeZone.current.identifier == "Asia/Seoul" ? "KST" : (TimeZone.current.abbreviation() ?? "") }
}

// MARK: - Root

struct DashboardRoot: View {
  @ObservedObject var m: DashboardModel
  var snapshot = false
  var body: some View {
    Themed {
      if AppPaths.translocated {
        TranslocatedPage()
      } else if m.needsSetup {
        SetupPage(s: m.setup, snapshot: snapshot)
      } else if m.showOnboarding {
        OnboardingPage(m: m, o: m.onboarding, s: m.settings, snapshot: snapshot)
      } else {
        DashboardBody(m: m, snapshot: snapshot)
      }
    }
  }
}

/// The window's frame: an icon rail on the app-shell fill, then ONE card that holds the section panel and the page side
/// by side (split by a hairline), then a 32 pt bottom bar under the card. Live, the window's titlebar band sits above it
/// all; offscreen it is drawn as a 32 pt strip so snapshots look like the window.
struct DashboardBody: View {
  @Environment(\.palette) var p
  @ObservedObject var m: DashboardModel
  let snapshot: Bool
  var body: some View {
    HStack(spacing: 0) {
      AppRail(m: m)
      VStack(spacing: 0) {
        HStack(spacing: 0) {
          // A PR tour gets the whole card: it has its own step list.
          if !(m.page == .reviews && m.tour != nil) {
            SpacePanel(m: m)
            Hairline(vertical: true)
          }
          VStack(spacing: 0) {
            PageHeader(m: m)
            Hairline()
            if m.shadowMode {
              Banner(icon: "eye", text: "연습 모드 — 답을 쓰기만 하고 보내지 않아요. 설정에서 실제 보내기로 바꿀 수 있어요.", button: "설정 열기") {
                m.settings.section = "trigger"
                m.page = .settings
              }
              Hairline()
            }
            if m.claudeMissing {
              ClaudeStrip(m: m, link: m.link)
              Hairline()
            }
            if m.loginItemOff {
              Banner(icon: "power", text: m.loginItemNote ?? "로그인할 때 자동으로 켜지지 않아요", button: "로그인할 때 자동으로 켜기") { m.turnOnLoginItem() }
              Hairline()
            }
            // Offscreen: pin the page to the top and crop the overflow (what the live ScrollView shows before scrolling).
            if m.page == .docs {
              DocsPage(d: m.docs, m: m, snapshot: snapshot)  // fills the card and scrolls itself
            } else if m.page == .reviews, let t = m.tour {
              TourWebView(file: t.file)  // the PR's tour in place of the list (scrolls itself)
            } else if snapshot {
              Color.clear.overlay(alignment: .top) { page.fixedSize(horizontal: false, vertical: true) }.clipped()
            } else {
              ScrollView { page }
            }
          }
          .background(p.canvas)
        }
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(p.surfaceBorder, lineWidth: 1))
        .shadow(color: .black.opacity(0.05), radius: 1.5, y: 1)
        .padding(.trailing, 8)
        BottomBar(m: m)
      }
    }
    .padding(.top, snapshot ? 32 : 0)
    .background(p.appShell)
  }

  var page: some View {
    VStack(alignment: .leading, spacing: 20) {
      switch m.page {
      case .overview: OverviewPage(m: m)
      case .activity: ActivityPage(m: m, snapshot: snapshot)
      case .reviews: ReviewsPage(m: m)
      case .actions: ActionsPage(m: m)
      case .progress: ProgressPage(m: m)
      case .status: StatusPage(m: m)
      case .docs: EmptyView()
      case .settings: SettingsPage(s: m.settings, m: m)
      }
    }
    .padding(24)
    .frame(maxWidth: .infinity, alignment: .topLeading)
  }
}

/// Claude 연결 필요: 연결하기 runs the bot's login (the browser) right here; 토큰으로 opens 설정 › 나. A bot that cannot log in
/// from here (no `onboard`) only points to the token, as before.
struct ClaudeStrip: View {
  @ObservedObject var m: DashboardModel
  @ObservedObject var link: ClaudeLinkModel
  var body: some View {
    let settings = { () -> Void in
      m.settings.section = "principal"
      m.page = .settings
    }
    if link.loggingIn {
      Banner(icon: "key", text: "브라우저가 열리면 승인해 주세요 · 봇의 Claude를 연결하는 중이에요", button: "취소", action: { link.cancelLogin() }, spinning: true)
    } else if link.canLogin {
      let failed = link.loginNote.flatMap { $0.1 == .bad ? $0.0 : nil }
      Banner(
        icon: "key", text: failed.map { "연결하지 못했어요 · \($0)" } ?? "봇의 Claude 연결이 필요해요 · 연결해야 답을 써요", button: "Claude 연결하기",
        action: { link.login() }, secondary: ("토큰으로", settings))
    } else {
      Banner(icon: "key", text: "봇의 Claude 연결이 필요해요 · 설정 › 나 › Claude 연결에서 토큰을 넣어 주세요", button: "설정 열기", action: settings)
    }
  }
}

// MARK: - Rail, section panel, bottom bar

/// The rail's sections; each one's pages are listed in the section panel.
enum RailSection: String, CaseIterable, Identifiable {
  case dashboard = "대시보드"
  case activity = "활동"
  case status = "상태"
  case docs = "문서"
  /// Drawn at the bottom of the rail with the utilities.
  case settings = "설정"
  var id: String { rawValue }
  var icon: String {
    switch self {
    case .dashboard: return "chart.bar"
    case .activity: return "list.bullet"
    case .status: return "waveform.path.ecg"
    case .docs: return "doc.text"
    case .settings: return "gearshape"
    }
  }
  var title: String { self == .activity ? "활동 기록" : rawValue }
  var home: Page {
    switch self {
    case .dashboard: return .overview
    case .activity: return .activity
    case .status: return .status
    case .docs: return .docs
    case .settings: return .settings
    }
  }
}

extension Page {
  var section: RailSection {
    switch self {
    case .overview, .reviews, .actions, .progress: return .dashboard
    case .activity: return .activity
    case .status: return .status
    case .docs: return .docs
    case .settings: return .settings
    }
  }
}

/// The icon rail: 56 pt wide; 48 pt square items, 12 pt corners, a 20 pt glyph over an 11 pt label; the workspace tile
/// on top, utilities at the bottom. A brand badge counts what waits on the owner; a dot marks 상태 only when it needs a look.
struct AppRail: View {
  @Environment(\.palette) var p
  @ObservedObject var m: DashboardModel
  var body: some View {
    let b = m.board
    let waiting = m.turn.count
    VStack(spacing: 4) {
      Text(String(AppInfo.name.prefix(1))).font(.system(size: 15, weight: .semibold)).foregroundStyle(p.fg)
        .frame(width: 32, height: 32)
        .background(p.surface, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(p.surfaceBorder, lineWidth: 1))
        .help(AppInfo.name)
        .padding(.top, 8).padding(.bottom, 12)
      ForEach(RailSection.allCases.filter { $0 != .settings }) { s in
        RailItem(
          icon: s.icon, label: s.rawValue, active: m.page.section == s,
          badge: s == .dashboard && waiting > 0 ? "\(waiting)" : nil,
          dot: s == .status ? p.attention(b.overall) : nil
        ) { m.page = s.home }
      }
      Spacer(minLength: 8)
      RailItem(icon: RailSection.settings.icon, label: RailSection.settings.rawValue, active: m.page.section == .settings) { m.page = .settings }
      RailItem(icon: "folder", label: "폴더", active: false) { NSWorkspace.shared.open(stateDir) }
        .help("기록 폴더 · 이 맥에만 저장")
    }
    .padding(.bottom, 10)
    .frame(width: 56)
    .frame(maxHeight: .infinity, alignment: .top)
  }
}

struct RailItem: View {
  @Environment(\.palette) var p
  let icon: String
  let label: String
  let active: Bool
  var badge: String? = nil
  var dot: Color? = nil
  var action: () -> Void
  @State private var hover = false
  var body: some View {
    Button(action: action) {
      VStack(spacing: 4) {
        Image(systemName: icon).font(.system(size: 17)).frame(height: 20)
        Text(label).font(.system(size: 11)).lineLimit(1)
      }
      .foregroundStyle(active || hover ? p.fg : p.mutedFg)
      .frame(width: 48, height: 48)
      .background(active ? p.sidebarAccent : hover ? p.sidebarAccent.opacity(0.6) : .clear, in: RoundedRectangle(cornerRadius: 12))
      .overlay(alignment: .topTrailing) {
        if let badge {
          Text(badge).font(.system(size: 10, weight: .semibold).monospacedDigit()).foregroundStyle(.white)
            .padding(.horizontal, 4).frame(minWidth: 16, minHeight: 16)
            .background(p.brand, in: Capsule())
            .offset(x: -2, y: 2)
        } else if let dot {
          Circle().fill(dot).frame(width: 7, height: 7).offset(x: -9, y: 9)
        }
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(PressStyle())
    .onHover { hover = $0 }
  }
}

/// The section panel: the left part of the card, 256 pt wide, sidebar fill, a hairline on its right. It
/// lists the current rail section's pages (or filters / health items) with quiet counts.
struct SpacePanel: View {
  @Environment(\.palette) var p
  @ObservedObject var m: DashboardModel
  var body: some View {
    let section = m.page.section
    VStack(alignment: .leading, spacing: 2) {
      Text(section.title).font(.system(size: 15, weight: .semibold)).foregroundStyle(p.fg)
        .padding(.horizontal, 12).frame(height: 48, alignment: .center)
      switch section {
      case .dashboard: dashboardItems
      case .activity: activityItems
      case .status: statusItems
      case .docs: DocsPanelItems(d: m.docs, imported: m.files.docs.count, pending: m.files.docs.filter { $0.status == "pending" }.count)
      case .settings: SettingsPanelItems(s: m.settings)
      }
      Spacer(minLength: 0)
    }
    .padding(.horizontal, 8)
    .frame(width: 256)
    .frame(maxHeight: .infinity, alignment: .top)
    .background(p.sidebar)
  }

  func group(_ t: String) -> some View {
    Text(t).font(TS.captionMedium).foregroundStyle(p.mutedFg).padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 4)
  }

  @ViewBuilder var dashboardItems: some View {
    let b = m.board
    let rc = reviewCounts(m.files.reviews, m.win)
    let pending = m.files.approvals.filter { $0.status == "pending" }.count
    let today = answerCounts(m.index.recs, window(.today, now: m.now, cal: m.cal))
    group("보기")
    SideItem(icon: Page.overview.icon, label: "개요", trailing: today.received > 0 ? "오늘 \(today.received)" : "", selected: m.page == .overview) {
      m.page = .overview
    }
    SideItem(
      icon: Page.reviews.icon, label: "PR 리뷰", trailing: rc.awaiting > 0 ? "\(rc.awaiting) 대기" : (rc.total > 0 ? "\(rc.total)" : ""),
      trailingColor: rc.awaiting > 0 ? p.warning : nil, selected: m.page == .reviews
    ) {
      m.page = .reviews
      m.tour = nil  // the list again
    }
    SideItem(
      icon: Page.actions.icon, label: m.actionsTitle, trailing: pending > 0 ? "\(pending) 대기" : "", trailingColor: pending > 0 ? p.warning : nil,
      selected: m.page == .actions
    ) { m.page = .actions }
    let working = m.files.workStatus?.count(\.inProgress) ?? 0
    SideItem(icon: Page.progress.icon, label: "진행 현황", trailing: working > 0 ? "진행 중 \(working)" : "", selected: m.page == .progress) {
      m.page = .progress
    }
    group("상태").padding(.top, 8)
    // One status item, one word: the details live in the 상태 section.
    SideItem(icon: "waveform.path.ecg", label: "봇", trailing: b.overallText, trailingColor: p.level(b.overall)) { m.page = .status }
  }

  @ViewBuilder var activityItems: some View {
    group("보기")
    ForEach(Filter.allCases) { f in
      let n = m.store.events.filter { f.keep($0) && (m.showSkipped || !$0.isNoise) }.count
      SideItem(icon: filterIcon(f), label: f.rawValue, trailing: n > 0 ? "\(n)" : "", selected: m.activityFilter == f) { m.activityFilter = f }
    }
  }

  func filterIcon(_ f: Filter) -> String {
    switch f {
    case .all: return "tray"
    case .sent: return "paperplane"
    case .asked: return "arrowshape.turn.up.left"
    case .reviews: return "checklist"
    }
  }

  @ViewBuilder var statusItems: some View {
    group("항목")
    ForEach(m.board.rows) { r in
      HStack(spacing: 10) {
        Text(r.label).font(TS.body).foregroundStyle(p.mutedFg)
        Spacer(minLength: 6)
        Text(String(r.value.split(separator: "·").first ?? Substring(r.value)).trimmingCharacters(in: .whitespaces))
          .font(.system(size: 12).monospacedDigit()).foregroundStyle(p.attention(r.level) ?? p.faint).lineLimit(1)
      }
      .padding(.horizontal, 12).frame(height: 32)
    }
  }
}

/// The bottom bar: 32 pt tall under the card. Left: a chip only when something needs a look (22 pt tall, canvas fill, a
/// thin ring, 12 pt medium). Right: the bot's word and its next check, muted.
struct BottomBar: View {
  @Environment(\.palette) var p
  @ObservedObject var m: DashboardModel
  var body: some View {
    let b = m.board
    let issue = b.rows.first { $0.level == .bad } ?? b.rows.first { $0.level == .warn }
    let next = b.rows.first { $0.id == "busy" }
    HStack(spacing: 16) {
      if let issue, let c = p.attention(issue.level) {
        Button { m.page = .status } label: {
          HStack(spacing: 6) {
            Image(systemName: issue.level == .bad ? "exclamationmark.circle" : "clock").font(.system(size: 12)).foregroundStyle(c)
            Text("\(issue.label) · \(issue.value)").font(TS.captionMedium).foregroundStyle(p.fg).lineLimit(1)
          }
          .padding(.leading, 6).padding(.trailing, 8).frame(height: 22)
          .background(p.canvas, in: RoundedRectangle(cornerRadius: 6))
          .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(p.surfaceBorder, lineWidth: 1))
          .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
      }
      Spacer(minLength: 0)
      Text(["봇 \(b.overallText)", next.map { "\($0.label) \($0.value)" }].compactMap { $0 }.joined(separator: " · "))
        .font(TS.caption).foregroundStyle(p.mutedFg).lineLimit(1)
    }
    .padding(.leading, 12).padding(.trailing, 18)
    .frame(height: 32)
  }
}

/// The page header: 48 pt tall, bottom hairline; title with a muted 16 pt icon, then tabs when there are
/// two or more; on the right muted meta, the page-scoped range (an outline button) and refresh.
struct PageHeader: View {
  @Environment(\.palette) var p
  @ObservedObject var m: DashboardModel
  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: m.page.icon).font(.system(size: 14)).foregroundStyle(p.mutedFg)
      switch m.page {
      case .docs: DocsHeader(d: m.docs, i: m.imports)
      case .settings: SettingsHeader(s: m.settings, m: m)
      case .reviews where m.tour != nil: TourHeader(m: m)
      default: headerTail
      }
    }
    .padding(.horizontal, 24)
    .frame(height: 48)
  }

  @ViewBuilder var headerTail: some View {
    HStack(spacing: 8) {
      // 활동 기록: the panel picks the filter; the header names it.
      Text(m.page == .activity ? m.activityFilter.rawValue : m.title(m.page)).font(TS.bodyMedium).foregroundStyle(p.fg).padding(.trailing, 8)
      if m.page == .overview {
        ForEach(OverviewTab.allCases, id: \.self) { t in TabText(text: t.rawValue, active: m.overviewTab == t) { m.overviewTab = t } }
      }
      Spacer()
      Text("\(m.tzLabel) · \(timeFmt.string(from: m.refreshedAt)) 갱신").font(TS.caption).foregroundStyle(p.mutedFg)
      if [.overview, .reviews, .actions].contains(m.page) {
        MenuButton(icon: "calendar", title: m.range.rawValue, options: Range.allCases.map { r in (r.rawValue, r == m.range, { m.range = r }) })
      }
      IconButton(icon: "arrow.clockwise", help: "새로고침 (⌘R)") { m.refresh() }
    }
  }
}

// MARK: - 개요

struct OverviewPage: View {
  @ObservedObject var m: DashboardModel
  var body: some View {
    switch m.overviewTab {
    case .usage:
      let turn = m.turn
      if !turn.isEmpty { TurnCard(items: turn, now: m.now) }
      KPIStrip(m: m)
      ChartCard(m: m)
      ChannelTable(m: m)
    case .errors:
      ErrorsTab(m: m)
    }
  }
}

/// A clickable table row: 40 tall, hover tint, ↗ when it opens something.
struct HoverRow<C: View>: View {
  @Environment(\.palette) var p
  var link: URL?
  /// Opens something in the app instead of the link (PR review tours); the link then lives in the context menu.
  var open: (() -> Void)? = nil
  var forceHover = false
  @ViewBuilder var content: (Bool) -> C
  @State private var hover = false
  var body: some View {
    let hot = (hover || forceHover) && (link != nil || open != nil)
    HStack(spacing: 12) {
      content(hot)
      HoverLink(visible: hot).frame(width: 12)
    }
    .padding(.horizontal, 16)
    .frame(height: 40)
    .background(hot ? p.hover : .clear)
    .contentShape(Rectangle())
    .onHover { hover = $0 }
    .onTapGesture {
      if let open { open() } else if let link { NSWorkspace.shared.open(link) }
    }
  }
}

struct TurnCard: View {
  @Environment(\.palette) var p
  let items: [TurnItem]
  let now: Date
  var body: some View {
    Card {
      VStack(spacing: 0) {
        CardHeader(title: "내 차례", count: "\(items.count)").padding(.horizontal, 16).padding(.top, 16).padding(.bottom, 12)
        Hairline()
        ForEach(Array(items.enumerated()), id: \.element.id) { i, it in
          if i > 0 { Hairline() }
          let left = it.deadline?.timeIntervalSince(now)
          let urgent = left.map { $0 < 3600 } ?? false
          HoverRow(link: it.link, forceHover: Env.hoverFirst && i == 0) { _ in
            Image(systemName: "clock").font(.system(size: 13)).foregroundStyle(urgent ? p.destructive : p.warning).frame(width: 16)
            Text(it.title).font(TS.body).foregroundStyle(p.fg).lineLimit(1)
            Text(it.detail).font(TS.body.monospacedDigit()).foregroundStyle(p.mutedFg).lineLimit(1)
            Spacer(minLength: 8)
            // A request without a deadline (none given) shows none.
            if let d = it.deadline, let left {
              Text(left <= 0 ? "만료 · 처리 대기" : "\(until(d, now: now)) 만료").font(.system(size: 12).monospacedDigit())
                .foregroundStyle(urgent ? p.destructive : p.mutedFg)
            }
          }
        }
      }
    }
    .help("Slack에서 승인 반응을 달면 처리")
  }
}

struct KPIStrip: View {
  @ObservedObject var m: DashboardModel
  var body: some View {
    let w = m.win
    let a = answerCounts(m.index.recs, w)
    let lat = latency(m.index.recs, w, m.cadence, m.cal)
    let rc = reviewCounts(m.files.reviews, w)
    let ac = actionCounts(m.files.approvals, w)
    let r = m.range.rawValue
    let latParts = durationParts(lat.median)
    let e = exceptions(m.index.recs, m.files, w)
    let failed = e.sendFailed + e.answerErrors + e.reviewFailed
    // A KPI hint is two or three short parts: the live split if there is one, else the restored count; then failures.
    // Rejections live on the 오류 tab.
    let routeParts = a.quick + a.deep > 0 ? ["빠르게 \(a.quick)", "깊게 \(a.deep)"] : (a.unknown > 0 ? ["복원 기록 \(a.unknown)"] : [])
    let answeredHint = (routeParts + (failed > 0 ? ["실패 \(failed)"] : [])).joined(separator: " · ")
    Card {
      HStack(spacing: 0) {
        KPI(label: "답한 요청 · \(r)", value: "\(a.answered)", sub: answeredHint)
        Hairline(vertical: true)
        KPI(label: "응답 시간 · 중앙값", parts: latParts.isEmpty ? [("—", "")] : latParts, sub: "낮 \(duration(lat.day)) · 밤 \(duration(lat.night))")
        Hairline(vertical: true)
        KPI(label: "PR 리뷰 · \(r)", value: "\(rc.total)", sub: "GitHub \(rc.github) · 승인 대기 \(rc.awaiting)")
        Hairline(vertical: true)
        // The value of the pack's first status line where it has one (every line, labelled, on hover), else the requests
        // still waiting.
        let pack = m.packStatus
        KPI(label: "\(m.actionsTitle) · \(r)", value: "\(ac.done)",
          sub: pack.first?.value ?? (["승인 대기 \(ac.pending)"] + (ac.failed > 0 ? ["실패 \(ac.failed)"] : [])).joined(separator: " · "),
          help: pack.isEmpty ? nil : pack.map { "\($0.label) \($0.value)" }.joined(separator: "\n"))
      }
      .fixedSize(horizontal: false, vertical: true)
    }
  }
}

struct ChartPoint: Identifiable {
  let id = UUID()
  let x: String
  let series: String
  let value: Double
}

struct ChartCard: View {
  @Environment(\.palette) var p
  @ObservedObject var m: DashboardModel
  var body: some View {
    let bs = buckets(m.index.recs, m.range, now: m.now, cal: m.cal)
    let (names, colors, points) = series(bs)
    let empty = points.allSatisfy { $0.value == 0 }
    // A categorical axis labels every bar: keep every 3rd hour / 5th day so labels never collide.
    let step = m.range == .today ? 3 : m.range == .month ? 5 : 1
    let ticks = bs.filter { (m.range == .today ? $0.id : bs.count - 1 - $0.id) % step == 0 }.map(\.label)
    Card {
      VStack(alignment: .leading, spacing: 12) {
        CardHeader(title: title) {
          HStack(spacing: 12) {
            Seg(items: ChartMode.allCases.map { ($0, $0.rawValue) }, selection: $m.chartMode)
          }
        }
        if empty {
          VStack(spacing: 8) {
            Image(systemName: "chart.bar").font(.system(size: 18)).foregroundStyle(p.faint)
            Text("이 기간 기록 없음").font(TS.caption).foregroundStyle(p.mutedFg)
          }
          .frame(maxWidth: .infinity, minHeight: 240)
          .background(p.muted.opacity(0.25), in: RoundedRectangle(cornerRadius: 6))
          .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(p.border, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
        } else {
          Chart(points) { pt in
            BarMark(x: .value("구간", pt.x), y: .value(m.chartMode == .latency ? "분" : "건수", pt.value), width: .ratio(0.6))
              .foregroundStyle(by: .value("종류", pt.series))
          }
          .chartForegroundStyleScale(domain: names, range: colors)
          .chartLegend(.hidden)
          .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { _ in
              AxisGridLine(stroke: StrokeStyle(lineWidth: 1)).foregroundStyle(p.border)
              AxisValueLabel().font(.system(size: 12).monospacedDigit()).foregroundStyle(p.mutedFg)
            }
          }
          .chartXAxis {
            AxisMarks(values: ticks) { v in
              AxisValueLabel(anchor: m.range == .month && v.index == v.count - 1 ? .topTrailing : .top)
                .font(.system(size: 12)).foregroundStyle(p.mutedFg)
            }
          }
          .frame(height: 240)
        }
      }
      .padding(16)
    }
  }

  var title: String {
    let unit = m.range == .today ? "시간별" : "하루별"
    switch m.chartMode {
    case .answers: return "\(unit) 답변"
    case .received: return "\(unit) 받은 메시지"
    case .latency: return "\(unit) 응답 시간 · 중앙값(분)"
    }
  }

  /// One solid series per mode: the bars the owner sees are never pale, and nothing needs a legend (there is no hover
  /// tooltip to name stacked parts). The quick/deep split is in the KPI hint, answered/skipped in the table.
  func series(_ bs: [Bucket]) -> ([String], [Color], [ChartPoint]) {
    let pts: [ChartPoint] = bs.map { b in
      switch m.chartMode {
      case .answers: return ChartPoint(x: b.label, series: "v", value: Double(b.answered))
      case .received: return ChartPoint(x: b.label, series: "v", value: Double(b.answered + b.refused + b.skipped))
      case .latency: return ChartPoint(x: b.label, series: "v", value: (b.latencyMedian ?? 0) / 60)
      }
    }
    return (["v"], [p.chart[0]], pts)
  }
}

enum DashboardFormat {
  static let dayTime: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "M/d HH:mm"
    return f
  }()
  static let day: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "M/d"
    return f
  }()
}

/// A ranked table: 16 pt header inset (12 pt below); caption column names; 40 pt rows with dividers, an 8 pt bar,
/// caption tabular numbers (the sorted column in ink). Names already carry "#": no glyph in front.
struct ChannelTable: View {
  @Environment(\.palette) var p
  @ObservedObject var m: DashboardModel
  var body: some View {
    let rows = channelRows(m.index.recs, m.win)
    let top = Double(rows.map(\.received).max() ?? 1)
    Card {
      VStack(spacing: 0) {
        CardHeader(title: "채널별", count: "\(rows.count)").padding(.horizontal, 16).padding(.top, 16).padding(.bottom, 12)
        Hairline()
        HStack(spacing: 12) {
          Text("채널").frame(maxWidth: .infinity, alignment: .leading)
          Text("받은 비중").frame(width: 160, alignment: .leading)
          Text("받음").frame(width: 52, alignment: .trailing)
          Text("답함").frame(width: 52, alignment: .trailing)
          Text("건너뜀").frame(width: 52, alignment: .trailing)
          Text("응답 시간").frame(width: 76, alignment: .trailing)
          Color.clear.frame(width: 12)
        }
        .font(TS.captionMedium).foregroundStyle(p.mutedFg).padding(.horizontal, 16).frame(height: 34)
        Hairline()
        if rows.isEmpty {
          Text("받은 메시지 없음").font(TS.label).foregroundStyle(p.mutedFg).frame(maxWidth: .infinity).padding(24)
        }
        ForEach(Array(rows.enumerated()), id: \.element.id) { i, r in
          if i > 0 { Hairline() }
          HoverRow(link: r.id == "DM" ? nil : slackBase.flatMap { URL(string: "\($0)/\(r.id)") }, forceHover: Env.hoverFirst && i == 0) { _ in
            Text(r.id == "DM" ? "DM" : m.store.channelName(r.id)).font(TS.bodyMedium).foregroundStyle(p.fg).lineLimit(1)
              .frame(maxWidth: .infinity, alignment: .leading)
            InlineBar(fraction: Double(r.received) / top)
            num("\(r.received)", 52, strong: true)
            num("\(r.answered)", 52)
            num("\(r.skipped)", 52)
            num(duration(r.latencyMedian), 76)
          }
        }
      }
      .padding(.bottom, 4)
    }
  }
  func num(_ s: String, _ w: CGFloat, strong: Bool = false) -> some View {
    Text(s).font(.system(size: 12, weight: strong ? .medium : .regular).monospacedDigit()).foregroundStyle(strong ? p.fg : p.mutedFg)
      .frame(width: w, alignment: .trailing)
  }
}

/// 오류 tab: errors get their own tab rather than crowding the usage chart. Numbers in ink.
struct ErrorsTab: View {
  @Environment(\.palette) var p
  @ObservedObject var m: DashboardModel
  var body: some View {
    let e = exceptions(m.index.recs, m.files, m.win)
    let r = m.range.rawValue
    Card {
      HStack(spacing: 0) {
        KPI(label: "전송 실패 · \(r)", value: "\(e.sendFailed)", sub: "Slack 게시")
        Hairline(vertical: true)
        KPI(label: "답변 오류 · \(r)", value: "\(e.answerErrors)", sub: "답변 생성")
        Hairline(vertical: true)
        KPI(label: "리뷰 실패 · \(r)", value: "\(e.reviewFailed)", sub: "PR 리뷰 실행")
        Hairline(vertical: true)
        KPI(label: "Slack 검색 실패 · \(r)", value: "\(e.searchFailed)", sub: "다음 검색에서 자동 재시도")
      }
      .fixedSize(horizontal: false, vertical: true)
    }
    Card {
      VStack(spacing: 0) {
        CardHeader(title: "그 밖").padding(.horizontal, 16).padding(.top, 16).padding(.bottom, 12)
        Hairline()
        line("거절한 질문", e.refused)
        Hairline()
        line("재시작", e.boots)
      }
      .padding(.bottom, 4)
    }
  }
  func line(_ k: String, _ v: Int) -> some View {
    HStack {
      Text(k).font(TS.body).foregroundStyle(p.fg)
      Spacer()
      Text("\(v)").font(.system(size: 12, weight: .medium).monospacedDigit()).foregroundStyle(p.fg)
    }
    .padding(.horizontal, 16).frame(height: 40)
  }
}

// MARK: - 활동 기록

struct ActivityPage: View {
  @Environment(\.palette) var p
  @ObservedObject var m: DashboardModel
  let snapshot: Bool
  var body: some View {
    let hidden = ActivityRows.hiddenCount(m.store, m.activityFilter, m.showSkipped)
    Card {
      VStack(alignment: .leading, spacing: 0) {
        CardHeader(title: "활동 기록", count: "\(m.store.events.filter { m.activityFilter.keep($0) && (m.showSkipped || !$0.isNoise) }.count)") {
          if hidden > 0 || m.showSkipped {
            TextButton(text: m.showSkipped ? "건너뜀 숨기기" : "건너뜀 \(hidden)") { m.showSkipped.toggle() }
          }
        }
        .padding(.horizontal, 16).padding(.top, 16).padding(.bottom, 8)
        Hairline()
        ActivityRows(store: m.store, filter: m.activityFilter, showSkipped: m.showSkipped, limit: snapshot ? 14 : nil, rowHeight: 36)
          .padding(.horizontal, 4)
      }
    }
  }
}

// MARK: - PR 리뷰

/// Status words without emoji; a glyph and colour only where the owner must act (waiting on ✅, failed).
func reviewStatus(_ s: String) -> (String, Level) {
  switch s {
  case "awaiting_approval": return ("승인 대기", .warn)
  case "posted": return ("GitHub 게시", .neutral)
  case "running": return ("리뷰 중", .neutral)
  case "queued": return ("대기열", .neutral)
  case "posting": return ("게시 중", .neutral)
  case "not_posted": return ("올리지 않음", .neutral)
  case "rejected": return ("거절", .neutral)
  case "expired": return ("만료", .neutral)
  case "failed": return ("실패", .bad)
  default: return (s, .neutral)
  }
}

struct StatusText: View {
  @Environment(\.palette) var p
  let text: String
  let level: Level
  var body: some View {
    HStack(spacing: 6) {
      if let c = p.attention(level) {
        Image(systemName: level == .bad ? "xmark.circle" : "clock").font(.system(size: 12)).foregroundStyle(c)
      }
      Text(text).font(TS.label).foregroundStyle(p.attention(level) ?? p.mutedFg)
    }
  }
}

struct ReviewsPage: View {
  @Environment(\.palette) var p
  @ObservedObject var m: DashboardModel
  var body: some View {
    let w = m.win
    let jobs = m.files.reviews
      .filter { j in msDate(j.createdAt).map(w.contains) ?? false || ["awaiting_approval", "running", "queued"].contains(j.status) }
      .sorted { $0.createdAt > $1.createdAt }
    let rc = reviewCounts(m.files.reviews, w)
    Card {
      HStack(spacing: 0) {
        KPI(label: "리뷰 · \(m.range.rawValue)", value: "\(rc.total)", sub: "GitHub 게시 \(rc.github)")
        Hairline(vertical: true)
        KPI(label: "승인 대기", value: "\(rc.awaiting)", sub: "승인 후 게시")
        Hairline(vertical: true)
        KPI(label: "실패", value: "\(rc.failed)", sub: "진행 중 \(rc.running)")
      }
      .fixedSize(horizontal: false, vertical: true)
    }
    Card {
      VStack(spacing: 0) {
        CardHeader(title: "리뷰", count: "\(jobs.count)").padding(.horizontal, 16).padding(.top, 16).padding(.bottom, 12)
        Hairline()
        HStack(spacing: 12) {
          Text("PR").frame(maxWidth: .infinity, alignment: .leading)
          Text("상태").frame(width: 130, alignment: .leading)
          Text("요청").frame(width: 92, alignment: .trailing)
          Text("걸린 시간").frame(width: 68, alignment: .trailing)
          Text("지적").frame(width: 40, alignment: .trailing)
          Color.clear.frame(width: 12)
        }
        .font(TS.captionMedium).foregroundStyle(p.mutedFg).padding(.horizontal, 16).frame(height: 34)
        Hairline()
        if jobs.isEmpty {
          Text("리뷰 없음").font(TS.label).foregroundStyle(p.mutedFg).frame(maxWidth: .infinity).padding(24)
        }
        ForEach(Array(jobs.enumerated()), id: \.element.id) { i, j in
          if i > 0 { Hairline() }
          let st = reviewStatus(j.status)
          let took = j.result?.stats?.minutes.map { duration($0 * 60) } ?? (j.finishedAt.map { duration(($0 - j.createdAt) / 1000) } ?? "—")
          let github = j.githubUrl.flatMap(URL.init(string:))
          let slack = slackLink(channel: j.channel, ts: j.approvalMsgTs ?? j.threadTs, threadTs: j.threadTs)
          let name = "\(j.repo.split(separator: "/").last.map(String.init) ?? j.repo)#\(j.number)"
          // A tour (state/review-tours/) opens in the app; GitHub and the Slack thread move to the context menu.
          let tour = Tours.latest(repo: j.repo, number: j.number)
          let ref = tour.map { TourRef(file: $0, title: name, github: github, slack: slack) }
          HoverRow(link: github ?? slack, open: ref.map { r in { m.tour = r } }) { _ in
            HStack(spacing: 6) {
              Text(name).font(TS.bodyMedium.monospacedDigit()).foregroundStyle(p.fg)
              if tour != nil { Image(systemName: "rectangle.split.2x1").font(.system(size: 11)).foregroundStyle(p.faint).help("코드와 함께 보기") }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            StatusText(text: st.0, level: st.1).frame(width: 130, alignment: .leading)
            cap(msDate(j.createdAt).map { DashboardFormat.dayTime.string(from: $0) } ?? "", 92)
            cap(took, 68)
            cap(j.result?.findings.map { "\($0.count)" } ?? "—", 40)
          }
          .contextMenu {
            if let ref { Button("코드와 함께 보기") { m.tour = ref } }
            if let github { Button("GitHub에서 열기") { NSWorkspace.shared.open(github) } }
            if let slack { Button("Slack 스레드 열기") { NSWorkspace.shared.open(slack) } }
          }
        }
      }
      .padding(.bottom, 4)
    }
  }
  func cap(_ s: String, _ w: CGFloat) -> some View {
    Text(s).font(.system(size: 12).monospacedDigit()).foregroundStyle(p.mutedFg).frame(width: w, alignment: .trailing)
  }
}

// MARK: - 작업: requests an installed pack carries out after the owner's ✅

func actionStatus(_ s: String) -> (String, Level) {
  switch s {
  case "done": return ("실행됨", .neutral)
  case "pending": return ("승인 대기", .warn)
  case "executing": return ("실행 중", .neutral)
  case "failed": return ("실패", .bad)
  case "expired": return ("만료", .neutral)
  case "rejected": return ("거절", .neutral)
  default: return (s, .neutral)
  }
}

struct ActionsPage: View {
  @Environment(\.palette) var p
  @ObservedObject var m: DashboardModel
  var body: some View {
    let w = m.win
    let ac = actionCounts(m.files.approvals, w)
    let items = m.files.approvals.filter { a in msDate(a.createdAt).map(w.contains) ?? false || a.status == "pending" }.sorted { $0.createdAt > $1.createdAt }
    // The 수량 column only when some request carries an amount.
    let amounts = items.contains { $0.amount != nil }
    // The pack's own status lines, as it words them; no card when it reports none.
    if !m.packStatus.isEmpty {
      Card {
        VStack(alignment: .leading, spacing: 0) {
          ForEach(Array(m.packStatus.enumerated()), id: \.offset) { _, r in
            let c = r.warn == true ? p.warning : nil
            HStack(alignment: .firstTextBaseline, spacing: 12) {
              Text(r.label).font(TS.label).foregroundStyle(p.mutedFg).frame(width: 160, alignment: .leading)
              HStack(spacing: 6) {
                if let c { Image(systemName: "exclamationmark.circle").font(.system(size: 12)).foregroundStyle(c) }
                Text(r.value).font(TS.label.monospacedDigit()).foregroundStyle(c ?? p.fg)
              }
              Spacer(minLength: 0)
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
          }
        }
        .padding(.vertical, 8)
      }
      .frame(maxWidth: 560, alignment: .leading)
    }
    Card {
      VStack(spacing: 0) {
        CardHeader(title: "실행 · \(m.range.rawValue)", count: "\(items.count)") {
          Text("실행 \(ac.done) · 실패 \(ac.failed) · 대기 \(ac.pending)").font(TS.caption).foregroundStyle(p.mutedFg)
        }
        .padding(.horizontal, 16).padding(.top, 16).padding(.bottom, 12)
        Hairline()
        HStack(spacing: 12) {
          Text("내용").frame(maxWidth: .infinity, alignment: .leading)
          if amounts { Text("수량").frame(width: 100, alignment: .trailing) }
          Text("상태").frame(width: 110, alignment: .leading)
          Text("요청").frame(width: 92, alignment: .trailing)
          Color.clear.frame(width: 12)
        }
        .font(TS.captionMedium).foregroundStyle(p.mutedFg).padding(.horizontal, 16).frame(height: 34)
        Hairline()
        if items.isEmpty {
          Text("실행 없음").font(TS.label).foregroundStyle(p.mutedFg).frame(maxWidth: .infinity).padding(24)
        }
        ForEach(Array(items.enumerated()), id: \.element.id) { i, a in
          if i > 0 { Hairline() }
          let st = actionStatus(a.status)
          HoverRow(link: slackLink(channel: a.channel, ts: a.approvalMsgTs ?? a.threadTs, threadTs: a.threadTs)) { _ in
            Text(a.label).font(TS.bodyMedium).foregroundStyle(p.fg).lineLimit(1).truncationMode(.tail)
              .frame(maxWidth: .infinity, alignment: .leading).help(a.label)
            if amounts {
              Text(a.amount ?? "—").font(.system(size: 12).monospacedDigit()).foregroundStyle(p.fg).lineLimit(1)
                .frame(width: 100, alignment: .trailing)
            }
            StatusText(text: st.0, level: st.1).frame(width: 110, alignment: .leading)
            Text(msDate(a.createdAt).map { DashboardFormat.dayTime.string(from: $0) } ?? "").font(.system(size: 12).monospacedDigit())
              .foregroundStyle(p.mutedFg).frame(width: 92, alignment: .trailing)
          }
        }
      }
      .padding(.bottom, 4)
    }
  }
}

// MARK: - 상태

/// A properties panel: key muted, value in ink; a glyph and colour only on rows
/// that need attention, and only those show their detail line. Healthy rows carry their detail as a tooltip.
struct StatusPage: View {
  @Environment(\.palette) var p
  @ObservedObject var m: DashboardModel
  var body: some View {
    let b = m.board
    let h = m.files.health
    Card {
      VStack(alignment: .leading, spacing: 0) {
        CardHeader(title: "상태") {
          Text(b.overallText).font(TS.captionMedium).foregroundStyle(p.level(b.overall))
        }
        .padding(.horizontal, 16).padding(.top, 16).padding(.bottom, 8)
        ForEach(b.rows) { r in
          let c = p.attention(r.level)
          HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(r.label).font(TS.label).foregroundStyle(p.mutedFg).frame(width: 110, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
              HStack(spacing: 6) {
                if let c { Image(systemName: "exclamationmark.circle").font(.system(size: 12)).foregroundStyle(c) }
                Text(r.value).font(TS.label.monospacedDigit()).foregroundStyle(c ?? p.fg)
              }
              if c != nil, !r.detail.isEmpty { Text(r.detail).font(TS.caption).foregroundStyle(p.mutedFg).fixedSize(horizontal: false, vertical: true) }
            }
            Spacer(minLength: 0)
          }
          .padding(.horizontal, 16).padding(.vertical, 8)
          .help(c == nil ? r.detail : "")
        }
      }
      .padding(.bottom, 8)
    }
    .frame(maxWidth: 560, alignment: .leading)
    if let h {
      Card {
        HStack(spacing: 0) {
          KPI(label: "마지막 검색", parts: durationParts(h.tick.ms.map { $0 / 1000 }).isEmpty ? [("—", "")] : durationParts(h.tick.ms.map { $0 / 1000 }),
            sub: "메시지 \(h.tick.found ?? 0) · 새 \(h.tick.fresh ?? 0)")
          Hairline(vertical: true)
          KPI(
            label: "검색 실패 · 7일", value: "\(h.failures.filter { msDate($0).map(window(.week, now: m.now, cal: m.cal).contains) ?? false }.count)",
            sub: h.tick.error.map { "마지막 원인 \(errorName($0))" } ?? "자동 재시도")
          Hairline(vertical: true)
          KPI(label: "알림으로 깨운 횟수", value: "\(h.signals.count)", sub: "\(ago(msDate(h.startedAt), now: m.now)) 시작 이후")
        }
        .fixedSize(horizontal: false, vertical: true)
      }
      .frame(maxWidth: 560, alignment: .leading)
    }
  }
  func errorName(_ c: String) -> String {
    ["parse": "응답 형식", "timeout": "시간 초과", "mcp": "Slack 연결", "other": "기타"][c] ?? c
  }
}

/// The PR 리뷰 header while a tour is shown: back to the list, which PR, and its GitHub / Slack links.
struct TourHeader: View {
  @Environment(\.palette) var p
  @ObservedObject var m: DashboardModel
  var body: some View {
    HStack(spacing: 8) {
      Button { m.tour = nil } label: {
        HStack(spacing: 4) {
          Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold))
          Text("PR 리뷰")
        }
        .font(TS.body).foregroundStyle(p.mutedFg).contentShape(Rectangle())
      }
      .buttonStyle(PressStyle()).help("목록으로")
      Text("/").font(TS.body).foregroundStyle(p.faint)
      Text(m.tour?.title ?? "").font(TS.bodyMedium.monospacedDigit()).foregroundStyle(p.fg)
      Spacer()
      if let g = m.tour?.github { TextButton(text: "GitHub", icon: "arrow.up.right") { NSWorkspace.shared.open(g) } }
      if let s = m.tour?.slack { TextButton(text: "Slack", icon: "arrow.up.right") { NSWorkspace.shared.open(s) } }
    }
  }
}
