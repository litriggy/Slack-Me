// 처음 설정: what the window shows while the data root has no config yet (a shared build's first run). Claude fills it
// in (SetupClaude.swift: the bot's `onboard` commands find the owner's Slack profile, channels and repos, and log the bot
// into Claude); the owner checks it and presses 시작. The app writes nothing itself: the save tool's "init" makes the
// bot's config and .env from the bot's template (it refuses to overwrite a config), a "config" patch then sets the preset
// (SetupPresets.swift), and "secret" puts a pasted Claude token into .env (never echoed back; the app holds it only until
// it is saved). Then a shared build adds itself to the login items and the supervisor starts the bot, in 연습 모드.

import AppKit
import ServiceManagement
import SwiftUI

/// True while 시작 is saving: the supervisor waits (the config exists a moment before the token is in .env).
var setupInProgress = false

/// One 점검 line.
struct SetupCheck: Equatable {
  let ok: Bool
  let value: String
  var detail = ""
}

/// Where Claude에게 맡기기 is.
enum DiscoverPhase: Equatable {
  case idle
  case running(since: Date)
  /// What was found, in a sentence.
  case done(String)
  case failed(String)
  var running: Bool {
    if case .running = self { return true }
    return false
  }
}

@MainActor
final class SetupModel: ObservableObject {
  @Published var name = ""
  @Published var role = ""
  @Published var pronoun = "they"
  @Published var slackId = ""
  /// Typed under 직접 추가, one per line (parseRepos).
  @Published var repos = ""
  /// Only in this field until "secret" is sent.
  @Published var token = ""
  /// What Claude found (and, for repos, the team's preset list), ticked or not; channels pasted here too, each with its
  /// switches (Channels.swift).
  @Published var channelItems: [SetupChannelItem] = []
  /// The 채널 링크 붙여 넣기 field, and what 추가 said.
  @Published var channelDraft = ""
  @Published var channelNote: (String, Level)?
  /// The pasted channels' names, asked of the bot (onboard channel).
  let channelLookup = ChannelLookup()
  @Published var repoItems = SetupAssist.presetItems(SetupModel.presetRepos())
  /// 직접 입력할게요: the form without asking Claude.
  @Published var manual = false
  /// The page's folded parts: 직접 추가 under the repos, the rest of a long list, the token as the other way.
  @Published var addRepos = false
  @Published var moreChannels = false
  @Published var moreRepos = false
  @Published var tokenOpen = false
  @Published private(set) var phase = DiscoverPhase.idle
  /// Claude has answered once: the form stays on the page from then on.
  @Published private(set) var reviewed = false
  @Published private(set) var problems: [String] = []
  /// A word under Claude에게 맡기기 (취소했어요).
  @Published private(set) var note: String?
  /// This install's bot has `onboard` (false: the manual path only, as before).
  @Published private(set) var assistAvailable: Bool
  /// A Claude token already in this data root's .env (a setup that stopped half way).
  @Published private(set) var envToken = false
  @Published private(set) var claude: SetupCheck?
  @Published private(set) var node: SetupCheck?
  /// What the bot row checks: node, or slackme-bot for the Swift engine.
  @Published private(set) var botLabel = "node"
  @Published private(set) var checking = false
  @Published private(set) var busy: String?
  @Published private(set) var error: String?
  /// While 시작's requests run (the page stays until they have all answered).
  @Published private(set) var active = false
  /// 설정 프리셋 (SetupPresets.swift): 추천 unless the owner picks another; 자세히 opens the pickers.
  @Published var preset = SetupPreset()
  @Published var presetOpen = false
  /// Why 시작 could not write the preset (setup still ends: the bot then starts with its own defaults).
  private(set) var presetError: String?
  /// What 시작 does outside the page (SetupIO: the selftest's fakes replace it).
  var io = SetupIO()
  /// Another install's bot already runs on this Mac (this one runs none before setup): setting up the same person again
  /// would answer twice. (Settable only for --setup-snapshot's `alone`.)
  var otherBotRunning = !runningBots().isEmpty
  weak var supervisor: Supervisor?
  /// Once the config exists, token saved or not; with the (scrubbed) reason when the token step failed.
  var onDone: ((_ tokenError: String?) -> Void)?
  /// The bot's Claude (its status and 연결하기), shared with 설정 › 나 and the dashboard strip.
  let link: ClaudeLinkModel
  /// The owner's Rex hosts discover found (Rex.swift), off until ticked.
  let rex = RexSetupModel()
  /// What Claude last put in the fields (SetupAssist.prefill).
  private var filled = SetupAssist.Fields()
  private var teamUrl: String?
  private var discoverRun: OnboardRun?
  /// Bumped by every run and 취소: a cancelled run's late answer fills nothing.
  private var discoverGen = 0

  init(link: ClaudeLinkModel? = nil) {
    self.link = link ?? ClaudeLinkModel()
    assistAvailable = AppPaths.onboardCommand("discover") != nil
  }

  /// <code root>/templates/team-preset.json {"repos": […]}: the team's repo list, prefilled.
  nonisolated static func presetRepos() -> String {
    guard let root = AppPaths.codeRoot, let d = try? Data(contentsOf: URL(fileURLWithPath: root).appendingPathComponent("templates/team-preset.json")),
      let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let r = j["repos"] as? [Any]
    else { return "" }
    return r.compactMap { $0 as? String }.joined(separator: "\n")
  }

  // MARK: - Input (pure, --selftest)

  /// A channel as init takes it.
  struct Channel: Equatable {
    let id: String
    let name: String
  }

  // Pasted channel links are read by ChannelRules.link (Channels.swift).

  /// A workspace link's address in the shape app-save.ts accepts (https:// + team or team.enterprise under Slack's
  /// domain); nil for Slack's own app. and www. hosts (as the bot's onboard channel teamUrl) and anything else. Matched
  /// by the domain's labels: no address is written out.
  nonisolated static func workspaceURL(host: String) -> String? {
    let l = host.lowercased().split(separator: ".").map(String.init)
    guard l.count == 3 || (l.count == 4 && l[1] == "enterprise"), Array(l.suffix(2)) == ["slack", "com"], l[0] != "app", l[0] != "www",
      l[0].range(of: "^[a-z0-9-]+$", options: .regularExpression) != nil
    else { return nil }
    return "https://" + l.joined(separator: ".")
  }

  /// One repo per line: https://github.com/org/repo (.git and a trailing / are fine), github.com/org/repo or org/repo.
  nonisolated static func parseRepos(_ text: String) -> (repos: [String], error: String?) {
    var out: [String] = []
    for (i, raw) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
      var s = raw.trimmingCharacters(in: .whitespaces)
      if s.isEmpty { continue }
      for scheme in ["https://", "http://"] where s.hasPrefix(scheme) { s.removeFirst(scheme.count) }
      if s.lowercased().hasPrefix("github.com/") { s.removeFirst("github.com/".count) }
      if s.hasSuffix("/") { s.removeLast() }
      if s.hasSuffix(".git") { s.removeLast(4) }
      guard s.range(of: "^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", options: .regularExpression) != nil else {
        return ([], "레포 \(i + 1)번째 줄을 알아보지 못했어요 · https://github.com/조직/레포 형태로 넣어 주세요")
      }
      let url = "https://github.com/\(s)"
      if !out.contains(url) { out.append(url) }
    }
    return (out, nil)
  }

  /// A Slack member id (U…, W… for Enterprise Grid), upper-cased.
  nonisolated static func memberId(_ s: String) -> String? {
    let v = s.trimmingCharacters(in: .whitespaces).uppercased()
    return v.range(of: "^[UW][A-Z0-9]{6,}$", options: .regularExpression) != nil ? v : nil
  }

  /// `claude setup-token` gives an OAuth token; an API key (sk-ant-api…) works too.
  nonisolated static func tokenKey(_ token: String) -> String { token.hasPrefix("sk-ant-api") ? "ANTHROPIC_API_KEY" : "CLAUDE_CODE_OAUTH_TOKEN" }

  // MARK: - Claude에게 맡기기

  /// Claude에게 맡기기 is on offer: the bot has `onboard` and its status did not say otherwise.
  var assistOffered: Bool { assistAvailable && link.state != .unsupported }
  /// The form: chosen (직접 입력할게요), Claude has answered, or there is no Claude to ask.
  var formShown: Bool { manual || reviewed || !assistOffered }
  /// The Claude에게 맡기기 card: on offer, or saying why it stopped.
  var showAssist: Bool { assistOffered || phase != .idle }
  /// The bot can log in from here (else the token field is the way, as before).
  var canConnect: Bool { assistAvailable && link.canLogin }
  var connected: Bool { SetupAssist.connected(link.state, envToken: envToken, typed: token) }
  /// What keeps 시작 off, said beside it.
  var startBlocker: String? {
    phase.running ? "Claude가 찾는 중이에요 · 끝나면 시작할 수 있어요" : SetupAssist.startBlocker(name: name, slackId: slackId, connected: connected)
  }
  /// Everything but the bot's Claude is there.
  var onlyClaudeMissing: Bool {
    !connected && !phase.running && SetupAssist.startBlocker(name: name, slackId: slackId, connected: true) == nil
  }
  /// Why Claude에게 맡기기 will likely not work (Claude Code missing or logged out, as the status says): said under the
  /// button, which stays on (the status can be wrong; discover's own answer says what went wrong).
  var discoverBlocker: String? {
    guard let s = link.status else { return nil }
    if s.claudePath == nil { return "Claude Code가 있어야 해요 · 위 준비를 확인해 주세요" }
    if !s.userLoggedIn { return "내 Claude Code 로그인이 필요해요 · 터미널에서 claude를 한 번 실행해 주세요" }
    return nil
  }
  /// The field still holds what Claude put there.
  var nameFilled: Bool { !filled.name.isEmpty && name == filled.name }
  var roleFilled: Bool { !filled.role.isEmpty && role == filled.role }
  var idFilled: Bool { !filled.slackId.isEmpty && slackId == filled.slackId }

  /// The page opened: the bot's word on Claude, the older checks (Claude Code by its version, the bot's binary) for when
  /// that word cannot come, and a token already in .env.
  func appeared() {
    envToken = claudeTokenSet(AppPaths.dataRoot + "/.env")
    if link.state == .unknown { link.refresh() }
    if claude == nil { runChecks() }
  }

  /// 다시 확인.
  func recheck() {
    envToken = claudeTokenSet(AppPaths.dataRoot + "/.env")
    link.refresh(force: true)
    runChecks()
  }

  /// `onboard discover`, then what it found into the page (never over what the owner typed).
  func discover() {
    guard busy == nil, !phase.running else { return }
    note = nil
    discoverGen += 1
    let gen = discoverGen
    phase = .running(since: Date())
    discoverRun = OnboardRun.start(.discover, command: AppPaths.onboardCommand("discover")) { [weak self] reply in
      guard let self, gen == self.discoverGen else { return }
      self.discoverRun = nil
      self.found(reply)
    }
  }

  func cancelDiscover() {
    guard phase.running else { return }
    discoverGen += 1
    discoverRun?.cancel()
    discoverRun = nil
    phase = .idle
    note = "취소했어요"
  }

  private func found(_ reply: [String: Any]) {
    rex.found(reply)
    reviewed = true
    if reply["unsupported"] as? Bool == true {
      assistAvailable = false
      return phase = .failed("이 봇은 아직 자동으로 채우지 못해요 · 아래에 직접 넣어 주세요")
    }
    guard let d = OnboardDiscovery.parse(reply) else {
      problems = ((reply["problems"] as? [Any]) ?? []).compactMap { $0 as? String }.filter { !$0.isEmpty }
      return phase = .failed((reply["error"] as? String) ?? "찾지 못했어요")
    }
    apply(d)
    phase = .done(SetupAssist.summary(d))
  }

  /// What Claude found, into the page: the fields it may fill (SetupAssist.prefill) and the lists (merged, ticks kept).
  func apply(_ d: OnboardDiscovery) {
    let r = SetupAssist.prefill(.init(name: name, role: role, slackId: slackId), last: filled, profile: d.profile)
    name = r.fields.name
    role = r.fields.role
    slackId = r.fields.slackId
    filled = r.filled
    channelItems = SetupAssist.mergeChannels(channelItems, d.channels)
    repoItems = SetupAssist.mergeRepos(repoItems, d.repos)
    if let t = d.profile?.teamUrl { teamUrl = t }
    problems = SetupAssist.problems(d)
  }

  func toggleRepo(_ url: String) {
    if let i = repoItems.firstIndex(where: { $0.url == url }) { repoItems[i].checked.toggle() }
  }

  // MARK: - 시작

  /// The same init request as before (SetupAssist.request), then the preset (Presets.request) into the config it made,
  /// then the secret save only for a token typed here: the bot's own login (or a token already in .env) needs nothing
  /// more.
  func start() {
    guard busy == nil, !phase.running else { return }
    error = nil
    presetError = nil
    let built = SetupAssist.request(
      SetupAssist.Draft(
        name: name, role: role, pronoun: pronoun, slackId: slackId, channels: channelItems, repos: repoItems, typedRepos: repos, teamUrl: teamUrl))
    guard let op = built.op else { return error = built.error }
    guard connected else { return error = "봇의 Claude 연결이 필요해요 · 위에서 연결하거나 토큰을 붙여 넣어 주세요" }
    let secret = token.filter { !$0.isWhitespace }
    // init refuses to overwrite a config: a 시작 never silently skips it, whatever is on disk.
    active = true
    setupInProgress = true
    busy = "설정 만드는 중…"
    io.send(rex.adding(to: op)) { [weak self] reply in
      guard let self else { return }
      guard reply["ok"] as? Bool == true else {
        self.active = false
        setupInProgress = false
        return self.fail(reply["error"] as? String ?? "설정을 만들지 못했어요", secret)
      }
      // The config exists now: whatever the preset save answers, setup goes on (a failure is said once it is over).
      self.busy = "설정 프리셋 저장 중…"
      self.savePreset { presetError in
        self.presetError = presetError
        if secret.isEmpty { self.finish(tokenError: nil) } else { self.saveToken(SetupModel.tokenKey(secret), secret) }
      }
    }
  }

  /// The config exists now, so setup ends whatever this answers: a token that did not save is asked for again on the
  /// dashboard (the strip → 설정 › 나 › Claude 연결), never by stranding this page.
  private func saveToken(_ key: String, _ secret: String) {
    busy = "토큰 저장 중…"
    token = ""  // out of the field once it is sent, saved or not
    io.send(["kind": "secret", "key": key, "value": secret]) { [weak self] reply in
      guard let self else { return }
      let failed = reply["ok"] as? Bool == true ? nil : scrubToken("설정 때 토큰을 저장하지 못했어요: " + (reply["error"] as? String ?? "다시 넣어 주세요"), secret)
      self.finish(tokenError: failed)
    }
  }

  /// The message never carries the token.
  private func fail(_ why: String, _ secret: String) {
    busy = nil
    error = scrubToken(why, secret)
  }

  private func finish(tokenError: String?) {
    busy = nil
    active = false
    setupInProgress = false
    // A shared build opens at login as a login item; if this does not take, the dashboard's banner offers it again.
    if io.addsLoginItem, AppPaths.mode == .bundled, !AppPaths.translocated { _ = try? SMAppService.mainApp.register() }
    AppConfig.invalidate()
    onDone?(tokenError)
    if let e = presetError { Presets.tell(e) }
    supervisor?.kick()
  }

  // MARK: - 점검

  /// The claude CLI and what runs the bot (node, or slackme-bot for the Swift engine), off the main thread (claude
  /// --version can take seconds).
  func runChecks() {
    guard !checking else { return }
    checking = true
    let swift = AppPaths.engine == .swift
    botLabel = swift ? "slackme-bot" : "node"
    let cmd = AppPaths.botCommand()
    let env = cmd?.env ?? ProcessInfo.processInfo.environment
    let (claudePath, nodePath, bundled) = (AppPaths.claude(), cmd?.argv.first, AppPaths.mode == .bundled)
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let c = SetupModel.checkClaude(claudePath, env: env)
      // The Swift bot is checked by being there and executable: it is never run from here.
      let n = swift ? SetupModel.checkBot(nodePath, bundled: bundled) : SetupModel.checkNode(nodePath, env: env, bundled: bundled)
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          self?.claude = c
          self?.node = n
          self?.checking = false
        }
      }
    }
  }

  nonisolated static func checkClaude(_ path: String?, env: [String: String]) -> SetupCheck {
    guard let path else {
      return SetupCheck(
        ok: false, value: "찾지 못함",
        detail: "Claude Code를 설치하고, 터미널에서 claude를 한 번 실행해 로그인한 뒤, claude.ai 설정 → 커넥터에서 Slack을 연결해 주세요")
    }
    guard let r = runQuick(path, ["--version"], env: env, timeout: 15), r.status == 0, let line = firstLine(r.out) else {
      return SetupCheck(ok: false, value: "실행 안 됨", detail: "\(shortPath(path)) · 터미널에서 claude --version으로 확인해 주세요")
    }
    return SetupCheck(ok: true, value: line, detail: shortPath(path))
  }

  nonisolated static func checkNode(_ path: String?, env: [String: String], bundled: Bool) -> SetupCheck {
    guard let path else {
      return SetupCheck(ok: false, value: "찾지 못함", detail: bundled ? "앱 안에 node가 없어요 · 앱을 다시 받아 주세요" : "config/bot-launch.json, nvm, Homebrew 어디에도 없어요")
    }
    guard let r = runQuick(path, ["--version"], env: env, timeout: 10), r.status == 0, let line = firstLine(r.out) else {
      return SetupCheck(ok: false, value: "실행 안 됨", detail: shortPath(path))
    }
    return SetupCheck(ok: true, value: line, detail: shortPath(path))
  }

  nonisolated static func checkBot(_ path: String?, bundled: Bool) -> SetupCheck {
    guard let path, FileManager.default.isExecutableFile(atPath: path) else {
      return SetupCheck(ok: false, value: "찾지 못함", detail: bundled ? "앱 안에 slackme-bot이 없어요 · 앱을 다시 받아 주세요" : "config/bot-launch.json의 bin을 확인해 주세요")
    }
    return SetupCheck(ok: true, value: "있음", detail: shortPath(path))
  }

  nonisolated static func firstLine(_ s: String) -> String? {
    s.split(separator: "\n").first.map { String($0.trimmingCharacters(in: .whitespaces).prefix(80)) }.flatMap { $0.isEmpty ? nil : $0 }
  }
}

// MARK: - Claude 토큰 (.env)

/// A message as shown: never the token sent, nor anything shaped like a Claude key.
func scrubToken(_ text: String, _ secret: String) -> String {
  (secret.isEmpty ? text : text.replacingOccurrences(of: secret, with: "•••"))
    .replacingOccurrences(of: "sk-ant-[A-Za-z0-9_-]+", with: "•••", options: .regularExpression)
}

/// Whether a dotenv file gives CLAUDE_CODE_OAUTH_TOKEN or ANTHROPIC_API_KEY a non-empty value, read by the app's one
/// .env reader (ToolRules.envKeys: key names only, no value copied out, kept or shown, the bytes zeroed after). The app
/// never writes .env (app-save.ts "secret" does).
func claudeTokenSet(_ envFile: String) -> Bool {
  !ToolRules.envKeys(file: envFile).isDisjoint(with: ["CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY"])
}

// MARK: - Login item (shared build)

/// Whether macOS opens this app at login (SMAppService; the owner's checkout uses its LaunchAgent instead).
func loginItemEnabled() -> Bool { SMAppService.mainApp.status == .enabled }

/// Adds the login item. A note when it still needs approving in System Settings (opened for the owner) or failed.
@MainActor
func enableLoginItem() -> String? {
  do {
    try SMAppService.mainApp.register()
  } catch {
    return "켜지 못했어요 · 시스템 설정 → 일반 → 로그인 항목에서 \(AppInfo.name)를 켜 주세요"
  }
  guard SMAppService.mainApp.status == .requiresApproval else { return nil }
  SMAppService.openSystemSettingsLoginItems()
  return "시스템 설정 → 일반 → 로그인 항목에서 \(AppInfo.name)를 켜 주세요"
}

/// A short command's exit status and output, or nil when it does not start or finish within `timeout` seconds. Blocks:
/// call it off the main thread.
func runQuick(_ exe: String, _ args: [String], env: [String: String], timeout: Double) -> (status: Int32, out: String)? {
  let p = Process()
  p.executableURL = URL(fileURLWithPath: exe)
  p.arguments = args
  p.environment = env
  p.standardInput = FileHandle.nullDevice
  let out = Pipe()
  p.standardOutput = out
  p.standardError = out
  let done = DispatchSemaphore(value: 0)
  p.terminationHandler = { _ in done.signal() }
  do { try p.run() } catch { return nil }
  if done.wait(timeout: .now() + timeout) == .timedOut {
    p.terminate()
    return nil
  }
  return (p.terminationStatus, String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
}

// MARK: - Views

/// The whole window while setting up: a small hero with the steps' progress, then the steps, numbered on a rail —
/// 1 준비 (the owner's Claude Code, GitHub), 2 Claude에게 맡기기 (or what it found), 3 확인 (나, 지켜볼 채널, 코드 레포,
/// 원격 Rex, 설정 프리셋; there once Claude has answered, or on 직접 입력할게요), 4 Claude 연결 (the bot's own Claude:
/// 연결하기, or a token) — and 시작. Without `onboard` there is no Claude에게 맡기기: the manual page as before. It
/// draws in 시작하기's own tokens (SetupInk, Theme.swift); the parts are in SetupLook.swift.
struct SetupPage: View {
  let s: SetupModel
  var snapshot = false

  init(s: SetupModel, snapshot: Bool = false) {
    self.s = s
    self.snapshot = snapshot
  }

  var body: some View { SetupThemed { SetupScreen(s: s, snapshot: snapshot) } }
}

/// The page, inside 시작하기's tokens.
private struct SetupScreen: View {
  @Environment(\.palette) var p
  @Environment(\.ink) var ink
  @ObservedObject var s: SetupModel
  @ObservedObject var link: ClaudeLinkModel
  let snapshot: Bool

  init(s: SetupModel, snapshot: Bool) {
    _s = ObservedObject(wrappedValue: s)
    _link = ObservedObject(wrappedValue: s.link)
    self.snapshot = snapshot
  }

  var body: some View {
    if snapshot {
      form.background(p.appShell)  // its own height: the snapshot is as tall as the page
    } else {
      ScrollView { form }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(p.appShell)
        .onAppear { s.appeared() }
    }
  }

  var form: some View {
    let stages = s.stages
    let steps = zip(stages.map(\.stage), SetupSteps.marks(stages.map(\.state))).map { (stage: $0.0, mark: $0.1) }
    func mark(_ st: SetupStage) -> SetupMark { steps.first { $0.stage == st }?.mark ?? .upcoming }
    func number(_ st: SetupStage) -> Int { (steps.firstIndex { $0.stage == st } ?? 0) + 1 }
    return VStack(alignment: .leading, spacing: SetupMetrics.gap) {
      hero(steps).padding(.bottom, 6)
      readiness(number(.ready), mark(.ready))
      if s.showAssist { assist(number(.assist), mark(.assist)) }
      review(number(.review), mark(.review))
      connect(number(.connect), mark(.connect), last: !s.formShown)
      if s.formShown { footer(mark(.start)) }
    }
    .frame(maxWidth: 760, alignment: .leading)
    .padding(.horizontal, 32).padding(.top, 44).padding(.bottom, 52)
    .frame(maxWidth: .infinity)
    .foregroundStyle(p.fg)  // what is typed into the fields takes the page's ink
    .animation(.easeOut(duration: 0.2), value: s.formShown)
  }

  func hero(_ steps: [(stage: SetupStage, mark: SetupMark)]) -> some View {
    VStack(alignment: .leading, spacing: 22) {
      HStack(alignment: .center, spacing: 14) {
        IconView(size: 52).padding(-5.2)  // the app's own icon; its tile (80 % of the frame) lines up with the cards
        VStack(alignment: .leading, spacing: 5) {
          Text("\(AppInfo.name) 시작하기").font(SetupType.hero).foregroundStyle(ink.strong)
          Text("이 맥에서 내 이름으로 Slack에 답하는 봇을 돌려요. 처음에는 연습 모드라 답을 쓰기만 하고 보내지 않아요.")
            .font(TS.label).foregroundStyle(p.mutedFg).fixedSize(horizontal: false, vertical: true)
        }
      }
      SetupProgress(steps: steps)
      if s.otherBotRunning {
        SetupCallout(tone: .warn, text: "이 맥에서 다른 \(AppInfo.name) 봇이 돌고 있어요. 같은 사람으로 또 설정하면 답이 두 번 갈 수 있어요.")
      }
    }
  }

  // MARK: 1 준비

  func readiness(_ n: Int, _ m: SetupMark) -> some View {
    SetupStep(number: n, title: "준비", about: "봇이 이 맥에서 Claude를 쓸 수 있는지", mark: m) {
      TextButton(text: link.checking || s.checking ? "확인 중…" : "다시 확인", icon: "arrow.clockwise") { s.recheck() }
        .disabled(link.checking || s.checking)
    } content: {
      SetupCard(highlight: m == .current) {
        VStack(spacing: 0) {
          claudeRow
          Hairline()
          lastRow
          SetupCardFoot {
            Image(systemName: "link").font(.system(size: 11)).foregroundStyle(p.faint)
            Text("Slack은 claude.ai의 Slack 커넥터로 읽고 써요").font(TS.caption).foregroundStyle(p.mutedFg)
            Spacer(minLength: 8)
            TextButton(text: "커넥터 설정 열기", icon: "arrow.up.right") { NSWorkspace.shared.open(SetupAssist.connectorsURL) }
          }
        }
      }
    }
  }

  /// The owner's Claude Code: the bot's word when it has one, else the older check (its version).
  @ViewBuilder var claudeRow: some View {
    if let st = link.status {
      ReadyRow(label: "Claude Code", line: SetupAssist.claudeLine(st)) {
        if st.claudePath == nil { TextButton(text: "설치 안내", icon: "arrow.up.right") { NSWorkspace.shared.open(SetupAssist.claudeCodeURL) } }
      }
    } else if link.state == .unknown && s.assistAvailable {
      ReadyRow(label: "Claude Code", line: nil) { EmptyView() }
    } else {
      CheckRow(label: "Claude Code", check: s.claude, pending: s.checking)
    }
  }

  /// GitHub once the bot has answered; until then (or without `onboard`) the bot itself, as the old check had it.
  @ViewBuilder var lastRow: some View {
    if let st = link.status {
      ReadyRow(label: "GitHub", optional: true, line: SetupAssist.ghLine(st)) { EmptyView() }
    } else if link.state == .unknown && s.assistAvailable {
      ReadyRow(label: "GitHub", optional: true, line: nil) { EmptyView() }
    } else {
      CheckRow(label: s.botLabel, check: s.node, pending: s.checking)
    }
  }

  // MARK: 2 Claude에게 맡기기

  func assist(_ n: Int, _ m: SetupMark) -> some View {
    SetupStep(number: n, title: "Claude에게 맡기기", about: "내 Slack 프로필 · 채널 · 이 맥의 코드 레포를 찾아요", mark: m) {
      SetupCard(highlight: m == .current) {
        VStack(alignment: .leading, spacing: 0) {
          VStack(alignment: .leading, spacing: 14) {
            switch s.phase {
            case .idle: invite
            case .running(let since): running(since)
            case .done(let summary): done(summary)
            case .failed(let why): failed(why)
            }
          }
          .padding(18)
          if s.phase == .idle || s.phase.running { SetupCardFoot { privacy } }
        }
        .animation(.easeOut(duration: 0.2), value: s.phase)
      }
    }
  }

  var privacy: some View {
    Group {
      Image(systemName: "lock").font(.system(size: 11)).foregroundStyle(p.faint)
      Text(SetupAssist.privacy).font(TS.caption).foregroundStyle(p.mutedFg).fixedSize(horizontal: false, vertical: true)
    }
  }

  /// Before Claude was asked: the one button (smaller once the form is open).
  @ViewBuilder var invite: some View {
    if s.formShown {
      HStack(spacing: 10) {
        Image(systemName: "sparkles").font(.system(size: 13)).foregroundStyle(ink.accent)
        Text("Claude에게 맡기면 아래 칸을 채워 줘요").font(TS.body).foregroundStyle(p.fg)
        Spacer(minLength: 8)
        OutlineButton(text: "Claude에게 맡기기", icon: "sparkles") { s.discover() }
          .disabled(s.busy != nil).opacity(s.busy == nil ? 1 : 0.4)
      }
    } else {
      Text("Claude가 내 Slack 프로필과 자주 대화하는 채널, 이 맥의 코드 레포를 찾아 칸을 채워요. 확인하고 고치기만 하면 돼요.")
        .font(TS.body).foregroundStyle(p.fg).fixedSize(horizontal: false, vertical: true)
      HStack(spacing: 14) {
        AccentButton(text: "Claude에게 맡기기", icon: "sparkles", disabled: s.busy != nil) { s.discover() }
        TextButton(text: "직접 입력할게요") { s.manual = true }
        Spacer(minLength: 0)
      }
    }
    if let why = s.discoverBlocker { SetupCallout(tone: .warn, text: why) }
    if let n = s.note { Text(n).font(TS.caption).foregroundStyle(p.mutedFg) }
  }

  /// A status line at the top of the card: its glyph, the words, an action on the right.
  func headline<T: View>(_ icon: String, _ text: String, tint: Color, @ViewBuilder trailing: () -> T) -> some View {
    HStack(spacing: 8) {
      Image(systemName: icon).font(.system(size: 14)).foregroundStyle(tint)
      Text(text).font(TS.title).foregroundStyle(ink.strong)
      Spacer(minLength: 8)
      trailing()
    }
  }

  /// While Claude looks: the steps, 1분쯤 걸려요, 취소.
  func running(_ since: Date) -> some View {
    VStack(alignment: .leading, spacing: 14) {
      headline("sparkles", "Claude가 찾는 중이에요", tint: ink.accent) {
        TextButton(text: "취소", icon: "xmark") { s.cancelDiscover() }
      }
      TimelineView(.periodic(from: since, by: 1)) { ctx in
        let elapsed = max(0, ctx.date.timeIntervalSince(since))
        let step = SetupAssist.step(elapsed: elapsed)
        VStack(alignment: .leading, spacing: 10) {
          ForEach(Array(SetupAssist.steps.enumerated()), id: \.offset) { i, label in
            HStack(spacing: 9) {
              Group {
                if i < step {
                  Image(systemName: "checkmark.circle.fill").font(.system(size: 13)).foregroundStyle(ink.accent)
                } else if i == step {
                  Spinner()
                } else {
                  Image(systemName: "circle").font(.system(size: 13)).foregroundStyle(p.faint)
                }
              }
              .frame(width: 16)
              Text(label).font(TS.label).foregroundStyle(i < step ? p.mutedFg : i == step ? ink.strong : p.faint)
            }
          }
          Text("1분쯤 걸려요 · \(Int(elapsed))초 지났어요").font(TS.caption.monospacedDigit()).foregroundStyle(p.mutedFg).padding(.top, 2)
        }
      }
    }
  }

  func done(_ summary: String) -> some View {
    VStack(alignment: .leading, spacing: 12) {
      headline("checkmark.circle.fill", "Claude가 채웠어요", tint: ink.accent) {
        TextButton(text: "다시 찾기", icon: "arrow.clockwise") { s.discover() }
      }
      Text(summary).font(TS.body).foregroundStyle(p.mutedFg).fixedSize(horizontal: false, vertical: true)
      problemList
    }
  }

  func failed(_ why: String) -> some View {
    VStack(alignment: .leading, spacing: 12) {
      headline("exclamationmark.circle.fill", "Claude가 다 찾지 못했어요", tint: p.warning) {
        if s.assistOffered { TextButton(text: "다시 시도", icon: "arrow.clockwise") { s.discover() } }
      }
      problemLine(why)
      problemList
      Text("아래 칸은 직접 채워도 돼요").font(TS.caption).foregroundStyle(p.mutedFg)
    }
  }

  @ViewBuilder var problemList: some View {
    ForEach(Array(s.problems.enumerated()), id: \.offset) { _, t in problemLine(t) }
  }

  /// A problem in the bot's words, what to do about it, and the button that does it.
  func problemLine(_ t: String) -> some View {
    let kind = SetupAssist.problemKind(t)
    return SetupCallout(tone: .warn, text: t, hint: SetupAssist.problemHint(kind)) {
      if kind == .slackConnector {
        OutlineButton(text: "커넥터 설정 열기", icon: "arrow.up.right") { NSWorkspace.shared.open(SetupAssist.connectorsURL) }
      } else if kind == .claudeLogin {
        TextButton(text: "다시 확인", icon: "arrow.clockwise") { s.recheck() }
      }
    }
  }

  // MARK: 3 확인

  func review(_ n: Int, _ m: SetupMark) -> some View {
    SetupStep(number: n, title: "확인", about: "봇이 누구로, 어디서, 무엇을 읽고 답할지", mark: m) {
      if s.formShown {
        VStack(alignment: .leading, spacing: 24) {
          me
          channelList
          repoList
          RexSetupList(r: s.rex)
          SetupPresetCard(s: s)
        }
      } else {
        SetupCard {
          HStack(spacing: 10) {
            Image(systemName: "checklist").font(.system(size: 12)).foregroundStyle(p.faint)
            Text(s.phase.running ? "Claude가 다 찾으면 여기에 나와요" : "Claude가 찾은 내 프로필 · 채널 · 레포와 설정 프리셋을 여기서 확인하고 고쳐요")
              .font(TS.label).foregroundStyle(p.mutedFg).fixedSize(horizontal: false, vertical: true)
          }
          .padding(.horizontal, 16).padding(.vertical, 14)
        }
      }
    }
  }

  var me: some View {
    SetupGroup(title: "나", about: "봇이 누구로 답하는지") {
      SetupRow(label: "이름", help: s.nameFilled ? "Slack 프로필에서 가져왔어요 · 봇이 이 이름으로 답해요" : "봇이 이 이름으로 답해요") {
        SetupField(text: $s.name, placeholder: "예: 홍길동")
      }
      Hairline()
      SetupRow(label: "역할 한 줄", help: s.roleFilled ? "Slack 프로필의 직함이에요 · 봇이 나를 소개할 때 써요" : "봇이 나를 소개할 때 써요", optional: true) {
        SetupField(text: $s.role, placeholder: "예: 백엔드 엔지니어")
      }
      Hairline()
      SetupRow(label: "호칭", help: "봇이 나를 가리킬 때") { Seg(items: [("he", "그"), ("she", "그녀"), ("they", "they")], selection: $s.pronoun) }
      Hairline()
      SetupRow(label: "Slack 멤버 ID", help: s.idFilled ? "Slack 프로필에서 가져왔어요" : "Slack 프로필 → ⋮ → 멤버 ID 복사") {
        SetupField(text: $s.slackId, placeholder: "U로 시작하는 ID", mono: true)
      }
    }
  }

  /// Claude's channels (the suggested ones, then the rest folded) and the pasted ones, as in 설정 › 채널 (Channels.swift).
  var channelList: some View {
    let shown = s.channelItems.filter { $0.suggested || $0.on.call || $0.typed || s.moreChannels }
    return SetupGroup(title: "지켜볼 채널", about: "봇이 읽고 답하는 곳 · 비워 두면 나를 부르거나 DM할 때만 답해요") {
      ChannelEditor(
        draft: $s.channelDraft, note: s.channelNote, items: shown.map { ChannelEditor.Item(row: $0.row, detail: $0.reason) }, lookup: s.channelLookup,
        more: (s.channelItems.count - shown.count, { s.moreChannels = true }), empty: "채널 링크를 붙여 넣으면 이름을 찾아 추가해요",
        offNote: "시작할 때 넣지 않아요", add: { s.pasteChannels() }, set: { s.setChannel($0, $1, $2) }, remove: { s.removeChannel($0) }, findName: { s.findChannelName($0) })
    }
  }

  var repoList: some View {
    let shown = s.repoItems.filter { $0.suggested || $0.checked || s.moreRepos }
    return SetupGroup(title: "코드 레포", about: "답할 때 읽는 코드 · GitHub 레포만") {
      ForEach(shown) { r in
        let detail = [r.reason.isEmpty ? nil : r.reason, r.localPath.map(shortPath)].compactMap { $0 }.joined(separator: " · ")
        ChecklistRow(title: r.slug, detail: detail, checked: r.checked) { s.toggleRepo(r.url) }
        Hairline()
      }
      if shown.count < s.repoItems.count {
        more("다른 후보 \(s.repoItems.count - shown.count)개 더 보기") { s.moreRepos = true }
        Hairline()
      }
      if s.repoItems.isEmpty || s.addRepos || !s.repos.isEmpty {
        SetupRow(label: s.repoItems.isEmpty ? "레포" : "직접 추가", help: "한 줄에 하나: GitHub 주소", optional: true) {
          SetupLines(text: $s.repos, placeholder: "https://github.com/조직/레포")
        }
      } else {
        more("직접 추가", icon: "plus") { s.addRepos = true }
      }
    }
  }

  func more(_ text: String, icon: String = "chevron.down", _ action: @escaping () -> Void) -> some View {
    HStack {
      TextButton(text: text, icon: icon, action: action)
      Spacer()
    }
    .padding(.horizontal, 10).padding(.vertical, 6)
  }

  // MARK: 4 Claude 연결

  func connect(_ n: Int, _ m: SetupMark, last: Bool) -> some View {
    SetupStep(number: n, title: "Claude 연결", about: "봇이 답을 쓸 때 쓰는 Claude", mark: m, railGap: last ? nil : SetupMetrics.gap) {
      SetupCard(highlight: m == .current) { botRow }
    }
  }

  /// The bot's own Claude: 연결됨, or 연결하기 (the browser), with the token as the other way.
  var botRow: some View {
    let line =
      link.loggingIn
      ? ReadyLine(value: "브라우저가 열리면 승인해 주세요", level: .neutral, detail: "Claude 로그인 페이지에서 승인하면 여기로 돌아와요")
      : SetupAssist.botLine(link.state, envToken: s.envToken, typed: s.token.contains(where: { !$0.isWhitespace }))
    let byLogin = link.status?.botConnected == true || s.envToken
    let typed = s.token.contains { !$0.isWhitespace }
    let pending = link.state == .unknown && s.assistAvailable && !link.loggingIn && !typed && !s.envToken
    return VStack(alignment: .leading, spacing: 0) {
      ReadyRow(label: "봇의 Claude", line: pending ? nil : line, spinning: link.loggingIn) {
        if link.loggingIn {
          TextButton(text: "취소") { link.cancelLogin() }
        } else if s.canConnect && !s.connected && link.state != .unknown {
          OutlineButton(text: "Claude 연결하기", icon: "person.crop.circle.badge.checkmark") { link.login() }
        }
      }
      if let n = link.loginNote, n.1 != .ok, !link.loggingIn {
        Text(n.0).font(TS.caption).foregroundStyle(p.attention(n.1) ?? p.mutedFg).fixedSize(horizontal: false, vertical: true)
          .padding(.leading, 148).padding(.trailing, 16).padding(.bottom, 10)
      }
      if !byLogin || !s.token.isEmpty {
        VStack(alignment: .leading, spacing: 8) {
          if s.canConnect { DisclosureButton(text: "다른 방법: 토큰 붙여 넣기", open: $s.tokenOpen) }
          if s.tokenOpen || !s.canConnect || !s.token.isEmpty {
            SetupField(text: $s.token, placeholder: "sk-ant-oat01-…", secure: true, mono: true).frame(maxWidth: 360)
            CodeText(text: "터미널에서 claude setup-token을 실행하고 나온 토큰을 붙여 넣어요. 이 맥의 .env에만 저장해요")
          }
        }
        .padding(.leading, 148).padding(.trailing, 16).padding(.bottom, 12)
      }
    }
  }

  // MARK: 시작

  /// The last stop on the rail: what 시작 still waits for (or that it is ready), and 시작. The bot's Claude is connected
  /// in the step right above it.
  func footer(_ m: SetupMark) -> some View {
    let blocker = s.startBlocker
    let ready = blocker == nil && s.busy == nil && s.error == nil
    return VStack(alignment: .leading, spacing: 10) {
      HStack(alignment: .center, spacing: 0) {
        SetupBadge(number: nil, mark: m, size: SetupMetrics.badge).frame(width: SetupMetrics.gutter, alignment: .leading)
        HStack(alignment: .center, spacing: 10) {
          if let e = s.error {
            Image(systemName: "exclamationmark.circle").font(.system(size: 13)).foregroundStyle(p.destructive)
            Text(e).font(TS.body).foregroundStyle(p.destructive).fixedSize(horizontal: false, vertical: true)
          } else {
            if s.busy != nil { Spinner() }
            let hint = s.onlyClaudeMissing && s.canConnect ? "봇의 Claude를 연결하면 시작할 수 있어요" : blocker
            Text(s.busy ?? hint ?? "연습 모드로 시작해요 · 설정에서 언제든 바꿀 수 있어요")
              .font(ready ? TS.bodyMedium : TS.body).foregroundStyle(ready ? ink.strong : p.mutedFg).fixedSize(horizontal: false, vertical: true)
          }
          Spacer(minLength: 12)
          AccentButton(text: s.busy == nil ? "시작" : "시작 중…", disabled: s.busy != nil || blocker != nil, minWidth: 76) { s.start() }
        }
        .padding(.leading, 16).padding(.trailing, 12).padding(.vertical, 12)
        .background(s.error != nil ? ink.badSoft : ready ? ink.accentSoft : p.surface, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
          RoundedRectangle(cornerRadius: 10)
            .strokeBorder(s.error != nil ? p.destructive.opacity(0.3) : ready ? ink.accent.opacity(0.45) : p.surfaceBorder, lineWidth: 1))
      }
      (Text("기록과 설정은 이 맥의 ") + Text(shortPath(AppPaths.dataRoot)).font(SetupType.mono) + Text("에만 저장해요"))
        .font(TS.caption).foregroundStyle(p.faint).fixedSize(horizontal: false, vertical: true)
        .padding(.leading, SetupMetrics.gutter)
    }
  }
}

/// A setup row: label (and 선택 for optional ones) with its hint on the left, the control on the right.
struct SetupRow<C: View>: View {
  @Environment(\.palette) var p
  let label: String
  let help: String
  var optional = false
  @ViewBuilder var control: C
  var body: some View {
    HStack(alignment: .top, spacing: 16) {
      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 6) {
          Text(label).font(TS.body).foregroundStyle(p.fg)
          if optional { OptionalTag() }
        }
        Text(help).font(TS.caption).foregroundStyle(p.mutedFg).fixedSize(horizontal: false, vertical: true)
      }
      .frame(width: 300, alignment: .leading)
      Spacer(minLength: 0)
      control.frame(maxWidth: 370, alignment: .trailing)
    }
    .padding(.horizontal, 16).padding(.vertical, 12)
  }
}

/// A one-line field in the Settings look (UnitField's frame), left-aligned with a placeholder.
struct SetupField: View {
  @Environment(\.palette) var p
  @Binding var text: String
  var placeholder = ""
  var secure = false
  var mono = false
  @FocusState private var focused: Bool
  var body: some View {
    Group {
      if secure { SecureField(placeholder, text: $text) } else { TextField(placeholder, text: $text) }
    }
    .textFieldStyle(.plain).font(mono ? TS.body.monospaced() : TS.body)
    .focused($focused)
    .padding(.horizontal, 8).frame(height: 28)
    .background(p.canvas, in: RoundedRectangle(cornerRadius: 6))
    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(focused ? p.fg.opacity(0.35) : p.surfaceBorder, lineWidth: 1))
  }
}

/// A few lines, one item per line (LinesField's look), with a placeholder while empty.
struct SetupLines: View {
  @Environment(\.palette) var p
  @Binding var text: String
  let placeholder: String
  var body: some View {
    CodeEditor(text: $text, editable: true, textColor: NSColor(p.fg), inset: NSSize(width: 6, height: 6))
      .frame(height: 4 * 19 + 16)
      .background(p.canvas, in: RoundedRectangle(cornerRadius: 6))
      .overlay(alignment: .topLeading) {
        if text.isEmpty {
          Text(placeholder).font(.system(size: 13, design: .monospaced)).foregroundStyle(p.faint)
            .padding(.leading, 11).padding(.top, 6).allowsHitTesting(false)
        }
      }
      .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(p.surfaceBorder, lineWidth: 1))
  }
}

/// One 점검 line (ReadyRow's look, for a bot without `onboard`): muted key, the value in ink with the accent's tick;
/// colour only when something needs doing.
struct CheckRow: View {
  @Environment(\.palette) var p
  @Environment(\.ink) var ink
  let label: String
  let check: SetupCheck?
  let pending: Bool
  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 12) {
      Text(label).font(TS.label).foregroundStyle(p.mutedFg).frame(width: 120, alignment: .leading)
      VStack(alignment: .leading, spacing: 3) {
        if let c = check, !pending {
          HStack(spacing: 6) {
            Image(systemName: c.ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill").font(.system(size: 12)).foregroundStyle(c.ok ? ink.accent : p.warning)
            Text(c.value).font(TS.label.monospacedDigit()).foregroundStyle(c.ok ? p.fg : p.warning).lineLimit(1).truncationMode(.middle)
          }
          if !c.detail.isEmpty { CodeText(text: c.detail).textSelection(.enabled) }
        } else {
          HStack(spacing: 6) {
            if pending { Spinner() }
            Text(pending ? "확인 중…" : "—").font(TS.label).foregroundStyle(p.mutedFg)
          }
        }
      }
      Spacer(minLength: 0)
    }
    .padding(.horizontal, 16).padding(.vertical, 12)
  }
}

/// A filled button in the dashboard's look (the guide's 시작 · 다음 · 완료, 자료's 넣기): ink on the canvas colour.
/// 시작하기 has its own (AccentButton).
struct PrimaryButton: View {
  @Environment(\.palette) var p
  let text: String
  var disabled = false
  let action: () -> Void
  @State private var hover = false
  var body: some View {
    Button(action: action) {
      Text(text).font(TS.bodyMedium).foregroundStyle(p.canvas)
        .padding(.horizontal, 18).frame(height: 32)
        .background(p.primary.opacity(disabled ? 0.4 : hover ? 0.85 : 1), in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
    }
    .buttonStyle(PressStyle())
    .disabled(disabled)
    .onHover { hover = $0 }
  }
}

/// A shared build opened in place from a download runs from a random read-only copy (App Translocation): nothing is set
/// up or started from there; the window only says how to move it.
struct TranslocatedPage: View {
  @Environment(\.palette) var p
  var body: some View {
    let name = Bundle.main.bundleURL.lastPathComponent
    VStack(alignment: .leading, spacing: 12) {
      Image(systemName: "folder.badge.questionmark").font(.system(size: 28)).foregroundStyle(p.mutedFg)
      Text("응용 프로그램 폴더로 옮긴 뒤 다시 열어 주세요").font(.system(size: 20, weight: .semibold)).foregroundStyle(p.fg)
      Text("macOS가 이 앱을 임시 위치에서 열었어요. 이대로는 봇을 시작하지 않아요. Finder에서 \(name)을 응용 프로그램 폴더로 옮기고, 열리지 않으면 터미널에서:")
        .font(TS.body).foregroundStyle(p.mutedFg).fixedSize(horizontal: false, vertical: true)
      Text("xattr -dr com.apple.quarantine /Applications/\(name)").font(TS.body.monospaced()).foregroundStyle(p.fg).textSelection(.enabled)
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(p.surface, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(p.surfaceBorder, lineWidth: 1))
      HStack {
        Spacer()
        TextButton(text: "종료") { NSApp.terminate(nil) }
      }
    }
    .frame(maxWidth: 560, alignment: .leading)
    .padding(32)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(p.appShell)
  }
}

/// A slim strip under the dashboard's page header: 연습 모드, Claude 연결 필요, the login item.
struct Banner: View {
  @Environment(\.palette) var p
  let icon: String
  let text: String
  let button: String
  let action: () -> Void
  /// A second, quieter way (토큰으로).
  var secondary: (String, () -> Void)? = nil
  /// Something runs (the browser login): a spinner instead of the icon.
  var spinning = false
  var body: some View {
    HStack(spacing: 8) {
      if spinning { Spinner() } else { Image(systemName: icon).font(.system(size: 12)).foregroundStyle(p.mutedFg) }
      Text(text).font(TS.caption).foregroundStyle(p.fg).lineLimit(2)
      Spacer(minLength: 8)
      if let s = secondary { TextButton(text: s.0, action: s.1) }
      TextButton(text: button, action: action)
    }
    .padding(.horizontal, 24).padding(.vertical, 7)
    .background(p.muted.opacity(0.6))
  }
}

#if SLACKME_SELFTEST
/// `SlackMe --setup-snapshot <out.png> [--appearance dark] [--setup-state <step>[,<step>…]]`: the setup page for the
/// current data root, after a real 점검 (and `onboard status`), drawn through an offscreen window that is never shown (so
/// its text fields draw as they do live). Steps, in order: manual (직접 입력할게요), login (Claude 연결하기, then the status
/// again), running (2 s into Claude에게 맡기기; stopped after the picture), discover (until it answered), token (a made-up
/// token typed), preset (설정 프리셋 › 자세히 open), preset-changed (절약, a value and a switch changed), channels (FAKE
/// links pasted into 지켜볼 채널, until the bot answered), channels-pending (another pasted, not waited for), channels-off
/// (the other candidates opened, the first suggestion switched off), start (시작,
/// until its requests answered). For the page's look: alone (without the other-bot warning this Mac may give),
/// running-late (15 s in: the first step ticked), logging-in (the browser login waiting), starting (시작 while its
/// requests run), fold (the live, scrolling page at the window's 1200×780 instead of the whole page). They run this
/// install's own slackme-bot `onboard` and, for start, its save tool: only for a scratch build whose bot and save tool are
/// stubs, never a real install.
@MainActor
func setupSnapshot(_ out: String, dark: Bool, state: String? = nil) -> Bool {
  _ = NSApplication.shared
  NSApp.setActivationPolicy(.prohibited)
  let s = SetupModel()
  func spin(_ sec: Double, until: () -> Bool) {
    let end = Date().addingTimeInterval(sec)
    while !until() && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
  }
  s.runChecks()
  s.link.refresh(force: true)
  spin(25) { !s.checking && !s.link.checking }
  let steps = (state ?? "").split(separator: ",").map(String.init)
  for step in steps {
    switch step {
    case "alone": s.otherBotRunning = false
    case "manual": s.manual = true
    case "login":
      s.link.login()
      spin(60) { !s.link.loggingIn && !s.link.checking }
    case "running", "running-late":
      s.discover()
      spin(step == "running" ? 2 : 15) { false }
    case "logging-in":
      s.link.login()
      spin(0.8) { false }
    case "starting":
      s.start()
      spin(0.8) { false }
    case "discover":
      s.discover()
      spin(300) { !s.phase.running }
    case "token": s.token = "made-up-token-for-a-stub-save-tool"
    case "preset": s.presetOpen = true  // 설정 프리셋 › 자세히 open
    case "preset-changed":
      s.presetOpen = true
      s.preset.kind = .saving
      s.preset.set("answer.model", "opus")
      s.preset.sessionMemory = true
    case "channels", "channels-pending":
      ChannelLookup.allowInTests = true
      let slack = ["slack", "com"].joined(separator: ".")
      s.channelDraft = step == "channels" ? "https://team0fake.\(slack)/archives/C0FAKECHAN5 C0FAKECHAN6" : "C0FAKECHAN9"
      s.pasteChannels()
      if step == "channels" { spin(30) { !s.channelLookup.looking } }
    case "channels-off":
      s.moreChannels = true
      if let first = s.channelItems.first(where: \.suggested) { s.setChannel(first.id, .call, false) }
    case "start":
      s.start()
      spin(60) { s.busy == nil }
      print("setup start: \(s.error ?? "sent")")
    default: break
    }
  }
  defer { OnboardRun.stopAll() }
  let fold = steps.contains("fold")
  let page = Themed { SetupPage(s: s, snapshot: !fold) }.environment(\.colorScheme, dark ? .dark : .light)
  // The page's own height at the dashboard's width (or the window's first fold); the hosting view must not resize the
  // window to anything else.
  let fit = NSHostingController(rootView: page).sizeThatFits(in: NSSize(width: 1200, height: 10_000)).height
  let size = fold ? NSSize(width: 1200, height: 780) : NSSize(width: 1200, height: min(max(ceil(fit), 600), 4000))
  let host = NSHostingView(rootView: page)
  host.sizingOptions = []
  host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
  let win = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
  win.contentView = host
  host.frame = NSRect(origin: .zero, size: size)
  let settle = Date().addingTimeInterval(0.6)
  while Date() < settle { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
  host.layoutSubtreeIfNeeded()
  guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return false }
  host.cacheDisplay(in: host.bounds, to: rep)
  guard let png = rep.representation(using: .png, properties: [:]) else { return false }
  return (try? png.write(to: URL(fileURLWithPath: out))) != nil
}

/// Setup's input rules (`--selftest`).
func setupSelftest(_ check: (String, Bool) -> Void) {
  // Fake ids only, and Slack's domain put together here rather than written out: the shipped binary carries no workspace
  // address and no real Slack id (the release privacy gate checks its strings).
  // Pasted channel links: channelsSelftest (Channels.swift).
  let slack = ["slack", "com"].joined(separator: ".")
  check("setup: workspace address in app-save's shape",
    SetupModel.workspaceURL(host: "Team0Fake.enterprise.\(slack)") == "https://team0fake.enterprise.\(slack)"
      && SetupModel.workspaceURL(host: "a.b.\(slack)") == nil && SetupModel.workspaceURL(host: "team0fake.example.org") == nil)
  let rp = SetupModel.parseRepos("https://github.com/org/repo.git\ngithub.com/org/other/\norg/third\nhttps://github.com/org/repo")
  check("setup: repos normalised and deduped", rp.error == nil && rp.repos == ["https://github.com/org/repo", "https://github.com/org/other", "https://github.com/org/third"])
  check("setup: a non-GitHub repo is refused", SetupModel.parseRepos("https://gitlab.com/x/y").error != nil)
  check("setup: member id", SetupModel.memberId(" u0fakeuser1 ") == "U0FAKEUSER1" && SetupModel.memberId("C0FAKECHAN1") == nil && SetupModel.memberId("U12") == nil)
  check("setup: token kind", SetupModel.tokenKey("sk-ant-oat01-x") == "CLAUDE_CODE_OAUTH_TOKEN" && SetupModel.tokenKey("sk-ant-api03-x") == "ANTHROPIC_API_KEY")
  check("setup: errors never carry the token", scrubToken("bad: tok-fake-123 and sk-ant-oat01-Fake_9", "tok-fake-123") == "bad: ••• and •••")

  // .env status (Settings › 나 › Claude 토큰): temp files only.
  let env = NSTemporaryDirectory() + "slackme-selftest-\(getpid()).env"
  func tokenSet(_ text: String?) -> Bool {
    if let text { try? text.write(toFile: env, atomically: true, encoding: .utf8) } else { try? FileManager.default.removeItem(atPath: env) }
    defer { try? FileManager.default.removeItem(atPath: env) }
    return claudeTokenSet(env)
  }
  check("token status: set", tokenSet("SLACK_X=1\nCLAUDE_CODE_OAUTH_TOKEN=test-not-a-real-token\n"))
  check("token status: empty values are not set", !tokenSet("CLAUDE_CODE_OAUTH_TOKEN=\nANTHROPIC_API_KEY=\"\"\n") && !tokenSet("ANTHROPIC_API_KEY=   # none yet\r\n"))
  check("token status: no .env", !tokenSet(nil))
  check("token status: = and quotes in a value", tokenSet("export ANTHROPIC_API_KEY = \"ab=c'd==\"\r\n") && tokenSet("CLAUDE_CODE_OAUTH_TOKEN='x=\"y\"'\n"))
  check("token status: comments and longer keys do not count", !tokenSet("# CLAUDE_CODE_OAUTH_TOKEN=abc\nCLAUDE_CODE_OAUTH_TOKEN_OLD=abc\n"))
  check("token status: the last line for a key wins", !tokenSet("CLAUDE_CODE_OAUTH_TOKEN=abc\nCLAUDE_CODE_OAUTH_TOKEN=\n") && tokenSet("ANTHROPIC_API_KEY=\nANTHROPIC_API_KEY=abc\n"))
}
#endif
