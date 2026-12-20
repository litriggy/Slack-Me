// SlackMe — a Slack bot that answers as you, as one app: it runs the bot (slackme-bot) and the Slack-notification
// watcher (Supervisor.swift), and shows what they do in the menu bar and the dashboard. The views only read files the
// bot writes; the app never talks to Slack itself. It needs no permissions: Full Disk Access stays with the separate
// watcher app, so rebuilding this one never resets that grant. (The executable is named by the build; SlackMe here.)
//
//   SlackMe [--login]              the app (--login: started by launchd at login, icon only)
//   SlackMe --paths                print where this copy looks (mode, code and data roots, bot, save tool, watcher, claude) as JSON
//   SlackMe --make-icon <dir>      write AppIcon.iconset (build.sh turns it into AppIcon.icns)
//
// A test build only (mac/viewer/build.sh SELFTEST=1, compiled with -D SLACKME_SELFTEST); the app that ships has none
// of these, nor the SLACKME_TEST_* overrides they read (Inputs.swift's Env: any of them makes a test run):
//   SlackMe --selftest             check the dashboard's date/latency/threshold rules and the install rules (Paths.swift)
//   SlackMe --tour-snapshot <tour.html> <out.png>
//                                  render a PR review tour offscreen through the locked-down web view
//   SlackMe --supervise-test <empty dir>
//                                  run the supervisor against a fake bot in <dir> and print PASS/FAIL
//   SlackMe --snapshot out.png [--filter sent|asked|reviews]
//                                  render the popover once to a PNG and exit
//   SlackMe --snapshot out.png --view dashboard [--page overview|activity|reviews|actions|progress|status]
//           [--range today|week|month] [--appearance light|dark] [--height 900] [--section trigger|poll|…]
//           [--onboarding welcome|watcher|hooks|hub|projects|docs|done]
//           [--channels-add "<links>[;<links>…]" [--channels-wait <s>]]
//                                  render the dashboard; SLACKME_TEST_STATE_DIR / SLACKME_TEST_CONFIG / SLACKME_TEST_NOW
//                                  point it at a fixture (see mac/viewer/fixtures/dashboard); --page docs --section
//                                  imports shows 문서 › 자료; --onboarding draws that step of the first-run guide
//                                  (its projects step reads only SLACKME_TEST_CLAUDE_PROJECTS, a FAKE folder;
//                                  SLACKME_TEST_HOOKS=installed|missing, SLACKME_TEST_ONBOARDING_SKIPPED=<steps> and
//                                  SLACKME_TEST_ONBOARDING_PICK=<folders> draw made-up hook, skip and pick states);
//                                  --channels-add pastes into 설정 › 채널 and asks this install's slackme-bot for the
//                                  names (Channels.swift: a scratch build with a stub bot only)
//   SlackMe --knowledge-prompt <out.txt> [--save-tool <slackme-save>]
//                                  write the prompt 설정 › 팀 지식 › Claude로 채우기 copies (KnowledgeFill.swift),
//                                  for this data root (SLACKME_DATA_ROOT)
//   SlackMe --outside-config-test   with SLACKME_TEST_CONFIG (a scratch config it changes): no window open, the
//                                  dashboard model notices a config written behind it and reads it again
//   SlackMe --setup-snapshot <out.png> [--appearance dark] [--setup-state manual|running|discover|…[,…]]
//                                  render the first-run setup page (Setup.swift) offscreen for the current data root;
//                                  a state runs this install's slackme-bot `onboard` first (a scratch build with a stub);
//                                  the steps are listed at setupSnapshot
//   SlackMe --tools-snapshot <out.png> [--tools-view section|sheet] [--tools-step review|probed|edit|failed|…]
//                                  render 설정 › 도구 or its add sheet (ToolsViews.swift) offscreen with FAKE data
//   SlackMe --tools-e2e <package> [--set k=v]… [--approval a,b] [--edit-set k=v]  (keys as ENV=v lines on stdin;
//                                  SLACKME_DATA_ROOT under the temp folder) drive 설정 › 도구 through this install's bot
//   SlackMe --fda-snapshot <out.png> [--appearance dark] [--fda-state ask|checking|done|off|missing]
//                                  render the Full Disk Access panel (FullDiskAccess.swift) offscreen, never shown
//   SlackMe --preset-patch <config.json> [--preset saving|recommended|best]
//                                  print the config patch 시작 would send for that preset (Presets.swift), one JSON line
//   SlackMe --onboard-test <empty dir>
//                                  run the setup's onboard runner against stub programs in <dir>, print PASS/FAIL
//   SlackMe --save-test            send AGENTS.md's current text and an empty config patch through the save tool
//                                  (changes nothing): the whole save path, end to end
//   kill -USR1 <pid>               click the menu bar icon (popup) and log it
//   kill -USR2 <pid>               open/close the dashboard and log the window state
//   kill -INFO <pid>               draw the app's visible windows into state/viewer-capture-*.png and log it
// (Without the flag the app ignores these three signals.)

import AppKit
import SwiftUI
import os

/// `/usr/bin/log show --last 10m --predicate 'subsystem == "<the build's bundle id>"'`
let logger = Logger(subsystem: AppInfo.bundleID, category: "menubar")

/// The dashboard window's title; appPolicyUpdate finds the window by it.
let dashboardTitle = "\(AppInfo.name) 대시보드"

/// The dashboard window. While it is open the app is a regular app (Dock icon, ⌘-Tab, a menu bar of its own);
/// closing it returns to menu-bar-only.
@MainActor
final class DashboardWindow: NSObject, NSWindowDelegate {
  private(set) var window: NSWindow?
  var isVisible: Bool { window?.isVisible ?? false }
  let model: DashboardModel
  init(model: DashboardModel) { self.model = model }

  func show() {
    if window == nil {
      let w = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 1200, height: 780),
        styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
      w.title = dashboardTitle
      w.titlebarAppearsTransparent = true
      w.titleVisibility = .hidden
      w.isMovableByWindowBackground = true
      w.minSize = NSSize(width: 1000, height: 660)
      w.isReleasedWhenClosed = false
      w.delegate = self
      w.contentViewController = NSHostingController(rootView: DashboardRoot(m: model))
      w.setContentSize(NSSize(width: 1200, height: 780))
      w.center()
      w.setFrameAutosaveName(AppInfo.executable + "Dashboard")  // a build keeps its saved frame across renames of the app
      window = w
    }
    model.start()
    NSApp.setActivationPolicy(.regular)
    window?.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  func close() { window?.performClose(nil) }

  func windowWillClose(_ notification: Notification) {
    model.stop()
    DispatchQueue.main.async { MainActor.assumeIsolated { appPolicyUpdate() } }  // menu-bar-only unless a tour is open
  }

  #if SLACKME_SELFTEST
  func logState(_ why: String) {
    let w = window
    let content = w?.contentView?.fittingSize.height ?? 0
    logger.notice(
      "dashboard \(why, privacy: .public): visible=\(w?.isVisible ?? false, privacy: .public) key=\(w?.isKeyWindow ?? false, privacy: .public) policy=\(NSApp.activationPolicy().rawValue, privacy: .public) active=\(NSApp.isActive, privacy: .public) frame=\(NSStringFromRect(w?.frame ?? .zero), privacy: .public) content-fit-height=\(Int(content), privacy: .public)"
    )
  }
  #endif
}

/// Menu bar icon + popover in plain AppKit, so the icon's autosave name and first position are ours to set
/// (SwiftUI's MenuBarExtra gave no such control, and on a full, notched menu bar its icon was never seen).
/// Opening the app by hand (Finder, Spotlight, `open`) shows the dashboard, so it stays reachable even if the menu bar
/// fills up again.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
  let store = Store()
  /// nil in test runs (any SLACKME_TEST_* set): only the real app runs the real bot.
  let supervisor = Supervisor.live()
  private var item: NSStatusItem?
  private let popover = NSPopover()
  #if SLACKME_SELFTEST
  private var signals: [DispatchSourceSignal] = []
  #endif
  private var poweringOff = false
  private lazy var dashboard = DashboardWindow(model: DashboardModel(store: store))

  func applicationDidFinishLaunching(_ note: Notification) {
    supervisor?.start()
    TourWeb.prepare()  // compiles the no-network rule for PR review tours
    dashboard.model.supervisor = supervisor  // settings saves restart the bot when it is idle
    // Logout, restart, shutdown: everything is being stopped anyway, so quit without the 종료 question.
    NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main) {
      [weak self] _ in MainActor.assumeIsolated { self?.poweringOff = true }
    }

    // A new menu bar icon goes to the far left, which on a notched MacBook with many icons sits under the notch
    // (hidden). On first run, place it on the right, next to the system icons. Once the owner ⌘-drags it
    // elsewhere, macOS stores that position and this preset is no longer applied. Kept under the executable's name, so a
    // build keeps its icon where it was.
    let name = AppInfo.executable
    let key = "NSStatusItem Preferred Position \(name)"
    let saved = Bundle.main.bundleIdentifier.flatMap { UserDefaults.standard.persistentDomain(forName: $0)?[key] }
    if saved == nil { UserDefaults.standard.set(60.0, forKey: key) }

    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    item.autosaveName = name
    if let b = item.button {
      let img = NSImage(systemSymbolName: "bubble.left.and.text.bubble.right", accessibilityDescription: AppInfo.name)
      img?.isTemplate = true
      b.image = img
      b.toolTip = "\(AppInfo.name) — 봇 활동 기록"
      b.target = self
      b.action = #selector(togglePopover(_:))
    }
    self.item = item

    popover.behavior = .transient
    popover.contentSize = NSSize(width: 440, height: 600)
    popover.contentViewController = NSHostingController(
      rootView: ContentView(
        store: store, onDashboard: { [weak self] in self?.openDashboard() },
        onRestartBot: supervisor == nil ? nil : { [weak self] in self?.restartBot() }))

    installMainMenu()

    // A menu bar app has no windows most of the time: never let AppKit's automatic termination quit it.
    ProcessInfo.processInfo.disableAutomaticTermination("\(AppInfo.name) lives in the menu bar")

    // USR1, USR2 and INFO are ignored, so a stray one never ends the app. A test build makes them hooks that need no
    // screenshot: USR1 clicks the icon, USR2 opens/closes the dashboard; both log.
    for sig in [SIGUSR1, SIGUSR2, SIGINFO] { signal(sig, SIG_IGN) }
    #if SLACKME_SELFTEST
    onSignal(SIGUSR1) { [weak self] in self?.clickIcon() }
    // SIGINFO: the app draws its own visible windows into state/viewer-capture-*.png (its own pixels, so no
    // screen-recording permission and no prompt) — how the live layout is checked without screencapture.
    onSignal(SIGINFO) { [weak self] in self?.captureWindows() }
    onSignal(SIGUSR2) { [weak self] in
      guard let self else { return }
      if self.dashboard.isVisible { self.dashboard.close() } else { self.dashboard.show() }
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { self.dashboard.logState("usr2") }
    }
    #endif

    // Log where the icon ended up: an x left of the notch's right edge means it is hidden under the notch.
    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
      guard let w = self?.item?.button?.window else { return logger.error("menu bar icon: no window") }
      let from = NSScreen.main?.auxiliaryTopRightArea.map { Int($0.minX) } ?? 0
      let x = Int(w.frame.minX)
      logger.notice(
        "menu bar icon at x=\(x, privacy: .public) width=\(Int(w.frame.width), privacy: .public) visible-area-from=\(from, privacy: .public) \(x >= from ? "VISIBLE" : "HIDDEN", privacy: .public)"
      )
    }

    // Started at login (launchd's --login, or a shared build's login item): icon only. Opened by hand, not set up yet, run
    // from a translocated copy (it must say so), or with the first-run guide not shown yet: show the dashboard too.
    let atLogin = CommandLine.arguments.contains("--login") || launchedAsLoginItem()
    if !atLogin || !FileManager.default.fileExists(atPath: configURL.path) || AppPaths.translocated || dashboard.model.onboardingOpensWindow {
      // `--page docs|settings|…` opens the dashboard on that page (checking a live page without clicking).
      let a = CommandLine.arguments
      if let i = a.firstIndex(of: "--page"), i + 1 < a.count, let page = Page(arg: a[i + 1]) { dashboard.model.page = page }
      dashboard.show()
    }
  }

  /// macOS opened the app as a login item (a shared build registers itself with SMAppService; it gets no --login).
  private func launchedAsLoginItem() -> Bool {
    guard let e = NSAppleEventManager.shared().currentAppleEvent, e.eventID == AEEventID(kAEOpenApplication) else { return false }
    return e.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
  }

  /// Opening the app again while it runs (Finder, Spotlight, `open`, a Dock click) shows the dashboard.
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    dashboard.show()
    return true
  }

  /// Every quit by the owner (종료 in the popover, ⌥⌘Q, Dock ▸ Quit) asks first, then stops the bot and the watcher.
  /// A logout/restart/shutdown quits at once and stops nothing itself (the session ends them). launchd's SIGTERM
  /// (kickstart, a redeploy) never comes here: the app dies and the bot keeps running, to be taken over on restart.
  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    if poweringOff || quitForSession() { return .terminateNow }
    guard let sup = supervisor, sup.mode == .active else { return .terminateNow }
    popover.performClose(nil)
    NSApp.activate(ignoringOtherApps: true)
    let alert = NSAlert()
    alert.messageText = "\(AppInfo.name)를 종료할까요?"
    alert.informativeText = "봇과 알림 감시도 함께 멈춰요. 앱을 다시 열 때까지 Slack에 답하지 않아요."
    alert.addButton(withTitle: "종료")
    alert.addButton(withTitle: "취소")
    guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
    sup.stopAll { NSApp.reply(toApplicationShouldTerminate: true) }
    return .terminateLater
  }

  /// A setup's `onboard` run (discover, the browser login) leads its own process group: it stops with the app.
  func applicationWillTerminate(_ note: Notification) { OnboardRun.stopAll() }

  /// The quit Apple event's reason (kAEQuitReason 'why?'): logout, restart or shutdown, with or without the dialog.
  /// Read as both a type and an enumerated code: a miss would put the 종료 question in the way of a logout.
  private func quitForSession() -> Bool {
    func code(_ s: String) -> OSType { s.utf8.reduce(0) { $0 << 8 | OSType($1) } }
    guard let d = NSAppleEventManager.shared().currentAppleEvent?.attributeDescriptor(forKeyword: code("why?")) else { return false }
    let session = Set(["logo", "rlgo", "rrst", "rsdn", "rest", "shut"].map(code))
    return session.contains(d.typeCodeValue) || session.contains(d.enumCodeValue)
  }

  @objc private func restartBot() {
    popover.performClose(nil)
    restartBotAsking(supervisor)
  }

  @objc private func openBotLog() { NSWorkspace.shared.open(stateDir.appendingPathComponent(AppInfo.logName)) }

  private func openDashboard() {
    popover.performClose(nil)
    dashboard.show()
  }

  #if SLACKME_SELFTEST
  private func onSignal(_ sig: Int32, _ handler: @escaping @MainActor () -> Void) {
    signal(sig, SIG_IGN)
    let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    s.setEventHandler { Task { @MainActor in handler() } }
    s.resume()
    signals.append(s)
  }
  #endif

  /// Invisible while menu-bar-only; gives the dashboard ⌘W / ⌘R / ⌘Q / ⌘C while it is a regular app.
  private func installMainMenu() {
    let main = NSMenu()
    let appItem = NSMenuItem()
    main.addItem(appItem)
    let app = NSMenu()
    app.addItem(withTitle: "대시보드 닫기", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
    app.addItem(withTitle: "저장", action: #selector(saveCurrent), keyEquivalent: "s").target = self
    let refresh = app.addItem(withTitle: "새로고침", action: #selector(refreshDashboard), keyEquivalent: "r")
    refresh.target = self
    if supervisor != nil {
      app.addItem(.separator())
      app.addItem(withTitle: "봇 재시작", action: #selector(restartBot), keyEquivalent: "").target = self
      app.addItem(withTitle: "봇 로그 열기", action: #selector(openBotLog), keyEquivalent: "").target = self
    }
    app.addItem(.separator())
    // ⌘Q only puts the dashboard away: quitting outright stops the bot too (and launchd does not restart a clean
    // exit). A real quit is ⌥⌘Q here, or 종료 in the popover; both ask first (applicationShouldTerminate).
    let hide = app.addItem(withTitle: "메뉴 막대로 돌아가기", action: #selector(closeDashboard), keyEquivalent: "q")
    hide.target = self
    let quit = app.addItem(withTitle: "\(AppInfo.name) 종료 (봇도 멈춤)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    quit.keyEquivalentModifierMask = [.command, .option]
    appItem.submenu = app
    let editItem = NSMenuItem()
    main.addItem(editItem)
    let edit = NSMenu(title: "편집")
    // The editors (문서, 설정) get their keys from this menu: without these items ⌘Z/⌘X/⌘V/⌘F do nothing.
    edit.addItem(withTitle: "실행 취소", action: Selector(("undo:")), keyEquivalent: "z")
    edit.addItem(withTitle: "다시 실행", action: Selector(("redo:")), keyEquivalent: "Z")
    edit.addItem(.separator())
    edit.addItem(withTitle: "잘라내기", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    edit.addItem(withTitle: "복사", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    edit.addItem(withTitle: "붙여넣기", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    edit.addItem(withTitle: "모두 선택", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    edit.addItem(.separator())
    let find = edit.addItem(withTitle: "찾기", action: #selector(NSTextView.performFindPanelAction(_:)), keyEquivalent: "f")
    find.tag = Int(NSTextFinder.Action.showFindInterface.rawValue)
    editItem.submenu = edit
    NSApp.mainMenu = main
  }

  @objc private func refreshDashboard() { dashboard.model.refresh() }

  /// ⌘S: saves the open document, or the settings form.
  @objc private func saveCurrent() {
    switch dashboard.model.page {
    case .docs: dashboard.model.docs.save()
    case .settings: dashboard.model.settings.save()
    default: break
    }
  }

  #if SLACKME_SELFTEST
  private func captureWindows() {
    var wrote: [String] = []
    func grab(_ view: NSView?, _ name: String) {
      guard let v = view, v.window?.isVisible == true, v.bounds.width > 0,
        let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds)
      else { return }
      v.cacheDisplay(in: v.bounds, to: rep)
      guard let png = rep.representation(using: .png, properties: [:]) else { return }
      let url = stateDir.appendingPathComponent("viewer-capture-\(name).png")
      if (try? png.write(to: url)) != nil { wrote.append("\(name) \(Int(v.bounds.width))x\(Int(v.bounds.height))") }
    }
    grab(dashboard.window?.contentView, "dashboard")
    grab(popover.contentViewController?.view, "popover")
    logger.notice("capture: \(wrote.isEmpty ? "nothing visible" : wrote.joined(separator: ", "), privacy: .public)")
  }
  #endif
  @objc private func closeDashboard() { dashboard.close() }

  #if SLACKME_SELFTEST
  private func clickIcon() {
    item?.button?.performClick(nil)
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
      guard let self else { return }
      let view = self.popover.contentViewController?.view
      let size = view?.frame.size ?? .zero
      logger.notice(
        "icon click: popup shown=\(self.popover.isShown, privacy: .public) on-screen=\(view?.window?.isVisible ?? false, privacy: .public) size=\(Int(size.width), privacy: .public)x\(Int(size.height), privacy: .public) events=\(self.store.events.count, privacy: .public)"
      )
    }
  }
  #endif

  @objc private func togglePopover(_ sender: Any?) {
    guard let b = item?.button else { return }
    if popover.isShown {
      popover.performClose(sender)
      return
    }
    store.reload()
    popover.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
    NSApp.activate(ignoringOtherApps: true)
    popover.contentViewController?.view.window?.makeKey()
  }
}

/// The app icon: a dark rounded tile with a blue bar chart (generic; no other product's marks).
struct IconView: View {
  let size: CGFloat
  var body: some View {
    RoundedRectangle(cornerRadius: size * 0.225, style: .continuous)
      .fill(LinearGradient(colors: [hex(0x2b2b30), hex(0x18181b)], startPoint: .top, endPoint: .bottom))
      .overlay(
        Image(systemName: "chart.bar.fill")
          .font(.system(size: size * 0.46, weight: .semibold))
          .foregroundStyle(hex(0x59a6ff))
      )
      .padding(size * 0.1)  // the macOS icon grid: the tile is ~80% of the canvas
      .frame(width: size, height: size)
  }
}

/// 봇 재시작 from anywhere in the app. A restart mid-answer drops that answer for good (the message is already marked
/// seen): ask first in that case.
@MainActor
func restartBotAsking(_ supervisor: Supervisor?) {
  guard let supervisor else { return }
  if let b = Files.loadHealth()?.busy, b.kind == "answer" || b.phase == "answers" {
    NSApp.activate(ignoringOtherApps: true)
    let alert = NSAlert()
    alert.messageText = "지금 답변을 만드는 중이에요"
    alert.informativeText = "재시작하면 이 메시지에는 다시 답하지 않아요."
    alert.addButton(withTitle: "재시작")
    alert.addButton(withTitle: "취소")
    guard alert.runModal() == .alertFirstButtonReturn else { return }
  }
  supervisor.restartBot()
}

@MainActor
func writePNG(_ view: some View, to path: String, scale: CGFloat = 2) -> Bool {
  let r = ImageRenderer(content: view)
  r.scale = scale
  guard let cg = r.cgImage, let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else { return false }
  return (try? png.write(to: URL(fileURLWithPath: path))) != nil
}

@main
enum Entry {
  @MainActor static func main() {
    let args = CommandLine.arguments
    func arg(_ name: String) -> String? { args.firstIndex(of: name).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }

    if args.contains("--paths") {
      print(pathsJSON())
      exit(0)
    }
    if let dir = arg("--make-icon") {
      try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
      var ok = true
      for base in [16, 32, 128, 256, 512] {
        for scale in [1, 2] {
          let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
          ok = writePNG(IconView(size: CGFloat(base * scale)), to: "\(dir)/\(name)", scale: 1) && ok
        }
      }
      print(ok ? "iconset: \(dir)" : "iconset failed")
      exit(ok ? 0 : 1)
    }

    // The test modes: a test build only (mac/viewer/build.sh SELFTEST=1; the header lists them). The app that ships
    // has none of them, and given one of these arguments it just starts.
    #if SLACKME_SELFTEST
    if args.contains("--selftest") { exit(selftest() ? 0 : 1) }
    if let out = arg("--setup-snapshot") {
      let ok = setupSnapshot(out, dark: arg("--appearance") == "dark", state: arg("--setup-state"))
      print(ok ? "setup snapshot: \(out)" : "setup snapshot failed")
      exit(ok ? 0 : 1)
    }
    if let out = arg("--tools-snapshot") { exit(toolsSnapshot(out, args) ? 0 : 1) }
    if args.contains("--outside-config-test") { exit(outsideConfigTest() ? 0 : 1) }
    if let out = arg("--knowledge-prompt") {
      let ok = knowledgePrompt(out, saveTool: arg("--save-tool"))
      print(ok ? "knowledge prompt: \(out)" : "knowledge prompt: no config at \(configURL.path)")
      exit(ok ? 0 : 1)
    }
    if let pkg = arg("--tools-e2e") { exit(toolsE2E(pkg, args) ? 0 : 1) }
    if let out = arg("--fda-snapshot") {
      let ok = fdaSnapshot(out, dark: arg("--appearance") == "dark", state: arg("--fda-state"))
      print(ok ? "fda snapshot: \(out)" : "fda snapshot failed")
      exit(ok ? 0 : 1)
    }
    if let file = arg("--preset-patch") {
      guard let line = presetPatchJSON(file, arg("--preset")) else {
        print("preset patch: no config at \(file)")
        exit(1)
      }
      print(line)
      exit(0)
    }
    if let dir = arg("--supervise-test") { exit(superviseTest(dir) ? 0 : 1) }
    if let dir = arg("--onboard-test") { exit(onboardTest(dir) ? 0 : 1) }
    if let i = args.firstIndex(of: "--tour-snapshot"), i + 2 < args.count {
      let ok = tourSnapshot(args[i + 1], args[i + 2])
      print(ok ? "tour snapshot: \(args[i + 2])" : "tour snapshot failed")
      exit(ok ? 0 : 1)
    }
    // Saves nothing: sends the CURRENT text of AGENTS.md and an empty config patch through BotScript → the save tool, to
    // prove the whole save path (slackme-save, its protocol) without changing a byte.
    if args.contains("--save-test") {
      var replies: [String] = []
      let doc = DocFile.find("rules")
      let docData = FileManager.default.contents(atPath: doc.path) ?? Data()
      let cfgData = FileManager.default.contents(atPath: configURL.path) ?? Data()
      BotScript.run(["kind": "doc", "file": doc.saveKey!, "baseSha": sha256Hex(docData), "text": String(decoding: docData, as: UTF8.self)]) { r in
        replies.append("doc: \(r)")
        BotScript.run(["kind": "config", "mode": "patch", "baseSha": sha256Hex(cfgData), "changes": [], "confirmedPaths": []]) { r in
          replies.append("config: \(r)")
          BotScript.run(["kind": "doc", "file": "reviews", "baseSha": "x", "text": "x"]) { r in replies.append("read-only: \(r)") }
        }
      }
      let end = Date().addingTimeInterval(60)
      while replies.count < 3 && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
      replies.forEach { print($0) }
      exit(replies.count == 3 ? 0 : 1)
    }

    if let out = arg("--snapshot") {
      Env.snapshot = true
      let store = Store(live: false)
      if arg("--view") == "dashboard" {
        let model = DashboardModel(store: store)
        model.page = arg("--page").flatMap(Page.init(arg:)) ?? .overview
        model.range = ["today": Range.today, "week": .week, "month": .month][arg("--range") ?? ""] ?? .week
        model.chartMode = ["answers": ChartMode.answers, "received": .received, "latency": .latency][arg("--chart") ?? ""] ?? .answers
        model.overviewTab = arg("--tab") == "errors" ? .errors : .usage
        if let sec = arg("--section") { model.settings.section = sec }  // 설정: principal | trigger | poll | …
        if model.page == .settings { model.settings.refreshToken() }  // live, the row looks when it appears
        if model.page == .docs, arg("--section") == "imports" { model.docs.openImports() }
        if let step = arg("--onboarding").flatMap(OnboardingStep.init(rawValue:)) { model.showOnboardingForSnapshot(step) }
        if let add = arg("--channels-add") { channelsSnapshotAdd(model.settings, add, wait: arg("--channels-wait").flatMap(Double.init) ?? 0) }
        defer { OnboardRun.stopAll() }
        let scheme: ColorScheme = arg("--appearance") == "dark" ? .dark : .light
        let height = arg("--height").flatMap(Double.init) ?? 900
        let view = DashboardRoot(m: model, snapshot: true).frame(width: 1200, height: height).environment(\.colorScheme, scheme)
        let ok = writePNG(view, to: out)
        print(ok ? "snapshot: \(out) (dashboard \(model.page.rawValue), \(model.index.recs.count) records)" : "snapshot failed")
        return
      }
      let names: [String: Filter] = ["sent": .sent, "asked": .asked, "reviews": .reviews]
      let f = arg("--filter").flatMap { names[$0] } ?? .all
      // --button draws the header's 대시보드 button (it only appears when there is a handler).
      let view = ContentView(store: store, snapshot: true, filter: f, onDashboard: args.contains("--button") ? {} : nil)
        .background(Color(nsColor: .windowBackgroundColor))
      print(writePNG(view, to: out) ? "snapshot: \(out) (\(store.events.count) events)" : "snapshot failed")
      return
    }
    #endif

    // One menu bar icon only: a second launch (login item + a manual open) quietly steps aside.
    let me = ProcessInfo.processInfo.processIdentifier
    if let id = Bundle.main.bundleIdentifier,
      NSRunningApplication.runningApplications(withBundleIdentifier: id).contains(where: { $0.processIdentifier != me })
    {
      return
    }
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
  }
}
