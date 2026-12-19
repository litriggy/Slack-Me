// What this build is called and where it finds the bot's code and data, for the two ways the app is installed:
//   dev       built from a checkout (mac/viewer/build.sh records it as SlackMeRepoRoot): the bot runs in that checkout
//             (slackme-bot as config/bot-launch.json names it) and keeps its data there too, unless SLACKME_DATA_ROOT
//             says otherwise.
//   bundled   a shared build: the bot ships inside the app (slackme-bot, slackme-save and slackme-guard in
//             Contents/MacOS, its templates in Contents/Resources/bot, the watcher in Contents/Helpers) and keeps its
//             data in ~/Library/Application Support/SlackMe, passed to it as SLACKME_DATA_ROOT.
// SLACKME_DATA_ROOT set for the app points the data anywhere; it is not a test override.
// Names and ids come from the build (Info.plist, written by mac/viewer/build.sh), with neutral defaults here.

import Darwin
import Foundation

enum AppMode: String { case dev, bundled }

/// What the build says about itself (mac/viewer/build.sh writes these into Info.plist; a private wrapper can give its
/// own). Every default here is the public app's.
enum AppInfo {
  private static let info = Bundle.main.infoDictionary ?? [:]
  /// The name shown to the person.
  static let name = info["CFBundleDisplayName"] as? String ?? info["CFBundleName"] as? String ?? "SlackMe"
  /// The executable's name; also what the menu bar icon's and the dashboard window's saved positions are kept under.
  static let executable = info["CFBundleExecutable"] as? String ?? "SlackMe"
  static let bundleID = Bundle.main.bundleIdentifier ?? "app.slackme"
  /// SlackMeRepoRoot: the checkout this build came from (absent in a shared build).
  static let repoRoot = info["SlackMeRepoRoot"] as? String
  /// SlackMeWatcherName: the watcher app, <name>.app with the executable <name>.
  static let watcherName = info["SlackMeWatcherName"] as? String ?? "SlackMeWatcher"
  /// SlackMeConfigName / SlackMeLogName: the bot's config (config/<name>) and output log (state/<name>) in the data root.
  static let configName = info["SlackMeConfigName"] as? String ?? "slackme.json"
  static let logName = info["SlackMeLogName"] as? String ?? "slackme.log"
  /// SlackMeTokenSymbol: the unit a pack's amounts are shown in (none by default).
  static let tokenSymbol = info["SlackMeTokenSymbol"] as? String ?? ""
  /// " <symbol>" after an amount, or nothing.
  static var tokenSuffix: String { tokenSymbol.isEmpty ? "" : " " + tokenSymbol }
  /// SlackMeLegacyAgents: launchd labels that ran the bot before this app did; while one is installed the app only watches.
  static let legacyAgents = info["SlackMeLegacyAgents"] as? [String] ?? []
}

/// How one of the bot's programs runs (slackme-bot, slackme-save).
struct BotCommand: Equatable {
  var argv: [String]
  var cwd: String
  var env: [String: String]
}

enum AppPaths {
  static let home = NSHomeDirectory()

  private static let code = resolveCodeRoot(resources: Bundle.main.resourcePath, repo: AppInfo.repoRoot, exists: FileManager.default.fileExists(atPath:))
  static var mode: AppMode { code.mode }
  /// The bot's code root (templates/, vendor/), the folder its programs start in; nil when this build has none
  /// (nothing can run).
  static var codeRoot: String? { code.root }
  static let dataRoot = resolveDataRoot(env: ProcessInfo.processInfo.environment, home: home, mode: mode, repo: code.mode == .dev ? code.root : nil)
  /// Opened from a quarantined download in place: macOS runs it from a random read-only copy, where the login item and
  /// the watcher's path would not hold. The app then only asks to be moved (and runs nothing).
  static let translocated = isTranslocated(Bundle.main.bundlePath)

  /// Bundled when the app carries the bot (its templates in Contents/Resources/bot and Contents/MacOS/slackme-bot); dev
  /// when the build's checkout has the bot's package (swift/Package.swift).
  static func resolveCodeRoot(resources: String?, repo: String?, exists: (String) -> Bool) -> (mode: AppMode, root: String?) {
    if let r = resources, exists(r + "/bot/templates/config.json"), exists((r as NSString).deletingLastPathComponent + "/MacOS/slackme-bot") {
      return (.bundled, r + "/bot")
    }
    if let repo, exists(repo + "/swift/Package.swift") { return (.dev, repo) }
    return (.dev, nil)
  }

  /// SLACKME_DATA_ROOT (an absolute path, or ~/…), else by mode: dev → the checkout, bundled → Application Support. No
  /// file is looked at, so a shared build never lands on a checkout's bot and state.
  static func resolveDataRoot(env: [String: String], home: String, mode: AppMode, repo: String?) -> String {
    if var v = env[dataRootKey] {
      if v.hasPrefix("~/") { v = home + v.dropFirst() }
      if v.hasPrefix("/") { return URL(fileURLWithPath: v).standardizedFileURL.path }
    }
    if mode == .dev, let repo { return repo }
    return home + "/Library/Application Support/SlackMe"
  }

  static func isTranslocated(_ bundlePath: String) -> Bool { bundlePath.contains("/AppTranslocation/") }

  /// The bot a shared build carries (Contents/MacOS/slackme-bot, with slackme-save and slackme-guard beside it).
  static var bundledBot: String? {
    guard let u = Bundle.main.url(forAuxiliaryExecutable: "slackme-bot"), FileManager.default.isExecutableFile(atPath: u.path) else { return nil }
    return u.path
  }

  /// The bot's command (slackme-bot run), resolved now: bot-launch.json can change while the app runs.
  static func botCommand() -> BotCommand? {
    SwiftBot.botCommand(
      mode: mode, codeRoot: codeRoot, dataRoot: dataRoot, base: ProcessInfo.processInfo.environment, bundledBot: bundledBot,
      devLaunch: mode == .dev ? BotLaunch.configured() : nil, claude: mode == .bundled ? claude() : nil, home: home,
      isExecutable: FileManager.default.isExecutableFile(atPath:))
  }

  /// The save tool (slackme-save beside slackme-bot).
  static func saveCommand() -> BotCommand? {
    SwiftBot.saveCommand(
      mode: mode, codeRoot: codeRoot, dataRoot: dataRoot, base: ProcessInfo.processInfo.environment, bundledBot: bundledBot,
      devLaunch: mode == .dev ? BotLaunch.configured() : nil, claude: mode == .bundled ? claude() : nil, home: home,
      isExecutable: FileManager.default.isExecutableFile(atPath:))
  }

  /// `slackme-bot onboard <sub> --data-root <data root>` (SetupClaude.swift), resolved now; nil without the bot.
  static func onboardCommand(_ sub: String) -> BotCommand? {
    SwiftBot.onboardCommand(
      sub, mode: mode, codeRoot: codeRoot, dataRoot: dataRoot, base: ProcessInfo.processInfo.environment, bundledBot: bundledBot,
      devLaunch: mode == .dev ? BotLaunch.configured() : nil, claude: mode == .bundled ? claude() : nil, home: home,
      isExecutable: FileManager.default.isExecutableFile(atPath:))
  }

  /// The bot's config file in a data root.
  static func configFile(_ dataRoot: String) -> String { dataRoot + "/config/" + AppInfo.configName }

  /// The watcher this install runs (off when config watcher.enabled is false), or nil when it runs none.
  static func watcherSpec() -> WatcherSpec? {
    watcherSpec(
      mode: mode, dataRoot: dataRoot, repo: mode == .dev ? codeRoot : nil, bundlePath: Bundle.main.bundlePath, name: AppInfo.watcherName,
      config: configFile(dataRoot), enabled: AppConfig.value(["watcher", "enabled"]) as? Bool ?? true)
  }

  /// Dev: the checkout's own watcher (<repo>/mac/<name>.app, where its Full Disk Access grant lives), started without
  /// arguments as it always was (it finds its data root from where it sits), and only for the checkout's own data: a
  /// dev copy with its data elsewhere runs none (it would share that checkout's watcher). Bundled: the one in
  /// Contents/Helpers, told its data root and config.
  static func watcherSpec(mode: AppMode, dataRoot: String, repo: String?, bundlePath: String, name: String, config: String, enabled: Bool) -> WatcherSpec? {
    let app: String
    switch mode {
    case .dev:
      guard let repo, samePath(dataRoot, repo) else { return nil }
      app = repo + "/mac/\(name).app"
    case .bundled:
      app = bundlePath + "/Contents/Helpers/\(name).app"
    }
    return WatcherSpec(
      app: URL(fileURLWithPath: app), exe: app + "/Contents/MacOS/\(name)",
      args: mode == .bundled ? ["--data-root", dataRoot, "--config", config] : [], dataRoot: dataRoot, enabled: enabled)
  }

  /// The Claude Code CLI: the usual install places, then nvm's nodes (newest first).
  static func findClaude(home: String, isExec: (String) -> Bool, list: (String) -> [String]) -> String? {
    let fixed = [
      "\(home)/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude", "\(home)/.npm-global/bin/claude",
      "\(home)/.bun/bin/claude", "\(home)/.volta/bin/claude",
    ]
    let nvm = "\(home)/.nvm/versions/node"
    let versions = list(nvm).filter { $0.hasPrefix("v") }.sorted { $0.compare($1, options: .numeric) == .orderedDescending }
    return (fixed + versions.map { "\(nvm)/\($0)/bin/claude" }).first(where: isExec)
  }
  static func claude() -> String? {
    findClaude(home: home, isExec: FileManager.default.isExecutableFile(atPath:), list: { (try? FileManager.default.contentsOfDirectory(atPath: $0)) ?? [] })
  }

  /// A shared build's PATH: the folder of its binaries (slackme-guard for the hooks), the claude CLI's folder, then the
  /// usual places.
  static func bundledPATH(bin: String, claude: String?, home: String) -> String {
    let dirs = [(bin as NSString).deletingLastPathComponent] + [claude.map { ($0 as NSString).deletingLastPathComponent }].compactMap { $0 }
      + ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
    var seen = Set<String>()
    return dirs.filter { seen.insert($0).inserted }.joined(separator: ":")
  }

  /// The data root, as the app and the bot (and slackme-save) read it.
  static let dataRootKey = "SLACKME_DATA_ROOT"
}

func samePath(_ a: String, _ b: String) -> Bool {
  URL(fileURLWithPath: a).standardizedFileURL.path == URL(fileURLWithPath: b).standardizedFileURL.path
}

// MARK: - Which watcher is ours

/// The data root a watcher process runs for: its --data-root argument, else the watcher's own default, the folder its
/// app sits in two levels up (<root>/mac/<name>.app/Contents/MacOS/<name>). nil: its arguments cannot be read, and then
/// it is never taken for ours.
func watcherDataRoot(_ args: [String]?, exe: String) -> String? {
  guard let args else { return nil }
  if let i = args.firstIndex(of: "--data-root"), i + 1 < args.count { return args[i + 1] }
  var url = URL(fileURLWithPath: exe)
  for _ in 0..<5 { url = url.deletingLastPathComponent() }
  return url.path
}

/// A process is this install's watcher only when it runs exactly the spec's executable AND for its data root: nothing
/// else is ever adopted, tracked or signalled.
func isOurWatcher(exe: String?, args: [String]?, _ w: WatcherSpec) -> Bool {
  sameExecutable(exe, canonicalPath(w.exe)) && (watcherDataRoot(args, exe: w.exe).map { samePath($0, w.dataRoot) } ?? false)
}

/// This install's running watchers.
func ourWatchers(_ w: WatcherSpec) -> [pid_t] {
  pids(exe: w.exe).filter { isOurWatcher(exe: exePath($0), args: processArgs($0), w) }
}

/// The bot's config as the app last read it, re-read when the file changes (looked at no more than once a second). Read
/// only: every write goes through the save tool (slackme-save). Main thread.
enum AppConfig {
  private static var json: [String: Any]?
  private static var stamp = ""
  private static var checkedAt = Date.distantPast

  static func value(_ path: [String]) -> Any? {
    refresh()
    return jsonGet(json, path)
  }
  static func string(_ path: [String]) -> String? { value(path) as? String }

  /// After setup or a save: read it again at the next use.
  static func invalidate() {
    checkedAt = .distantPast
    stamp = ""
  }

  private static func refresh() {
    guard Date().timeIntervalSince(checkedAt) >= 1 else { return }
    checkedAt = Date()
    let attrs = try? FileManager.default.attributesOfItem(atPath: configURL.path)
    let s = "\((attrs?[.size] as? NSNumber)?.int64Value ?? -1)-\((attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
    guard s != stamp else { return }
    stamp = s
    json = (try? Data(contentsOf: configURL)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
  }
}

/// `SlackMe --paths`: where this copy looks, as one JSON object (codeRoot / watcher / bot: null when it has none;
/// botArgs: the bot's arguments after its executable; onboard: what the setup page asks, null without the Swift bot).
func pathsJSON() -> String {
  let bot = AppPaths.botCommand()
  let obj: [String: Any] = [
    "mode": AppPaths.mode.rawValue, "codeRoot": AppPaths.codeRoot ?? NSNull(), "dataRoot": AppPaths.dataRoot,
    "watcher": AppPaths.watcherSpec()?.app.path ?? NSNull(),
    "bot": bot?.argv.first ?? NSNull(), "botArgs": bot.map { Array($0.argv.dropFirst()) } ?? NSNull(),
    "save": AppPaths.saveCommand()?.argv.first ?? NSNull(), "onboard": AppPaths.onboardCommand("status")?.argv.first ?? NSNull(),
    "claude": AppPaths.claude() ?? NSNull(), "configExists": FileManager.default.fileExists(atPath: configURL.path),
  ]
  let data = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
  return String(decoding: data, as: UTF8.self)
}

#if SLACKME_SELFTEST
// MARK: - Selftest

/// The install rules (`--selftest`): where code and data live, which watcher is ours, which documents the editor lists
/// (how the bot starts: swiftBotSelftest). Made-up paths only.
func pathsSelftest(_ check: (String, Bool) -> Void) {
  let home = "/home/o", repo = "/home/o/repo", config = "/home/o/repo/config/bot.json"
  let support = "/home/o/Library/Application Support/SlackMe"
  func data(_ env: [String: String], _ mode: AppMode, _ r: String? = repo) -> String { AppPaths.resolveDataRoot(env: env, home: home, mode: mode, repo: r) }
  check("data root: SLACKME_DATA_ROOT, spaces kept", data(["SLACKME_DATA_ROOT": "/tmp/data root/"], .dev) == "/tmp/data root")
  check("data root: SLACKME_DATA_ROOT in a shared build too, ~/ expanded; no other name read",
    data(["SLACKME_DATA_ROOT": "/tmp/x"], .bundled) == "/tmp/x" && data(["SLACKME_DATA_ROOT": "~/my data"], .dev) == "/home/o/my data"
      && data(["DATA_ROOT": "/tmp/y"], .dev) == repo)
  check("data root: dev → the build's checkout", data([:], .dev) == repo)
  check("data root: bundled → Application Support, never a checkout", data([:], .bundled) == support)
  check("data root: empty or relative values ignored",
    data(["SLACKME_DATA_ROOT": ""], .dev) == repo && data(["SLACKME_DATA_ROOT": "rel/x"], .dev) == repo && data([:], .dev, nil) == support)
  check("the data root key is not a test override", !Env.isTestRun(["SLACKME_DATA_ROOT": "/x"]))
  check("test runs: any SLACKME_TEST_*, nothing else", Env.isTestRun(["SLACKME_TEST_NOW": "x"]) && !Env.isTestRun(["HOME": "/h", "TEST_NOW": "x"]))
  let res = "/A.app/Contents/Resources"
  let carried = [res + "/bot/templates/config.json", "/A.app/Contents/MacOS/slackme-bot"]
  check("code root: bundled when the app carries the bot (its templates and slackme-bot), even beside a checkout",
    AppPaths.resolveCodeRoot(resources: res, repo: repo, exists: { carried.contains($0) || $0 == repo + "/swift/Package.swift" }) == (.bundled, res + "/bot"))
  check("code root: templates without slackme-bot are not a bundled bot",
    AppPaths.resolveCodeRoot(resources: res, repo: nil, exists: { $0 == carried[0] }) == (.dev, nil))
  check("code root: dev when the build's checkout has the bot's package",
    AppPaths.resolveCodeRoot(resources: res, repo: repo, exists: { $0 == repo + "/swift/Package.swift" }) == (.dev, repo))
  check("code root: none without either", AppPaths.resolveCodeRoot(resources: res, repo: repo, exists: { _ in false }) == (.dev, nil)
    && AppPaths.resolveCodeRoot(resources: res, repo: nil, exists: { _ in true }).root == res + "/bot")
  check("translocation detected", AppPaths.isTranslocated("/private/var/folders/x/T/AppTranslocation/0A1B/d/SlackMe.app")
    && !AppPaths.isTranslocated("/Applications/SlackMe.app"))

  check("claude: ~/.local/bin first", AppPaths.findClaude(home: home, isExec: { _ in true }, list: { _ in [] }) == "/home/o/.local/bin/claude")
  check("claude: newest nvm node last",
    AppPaths.findClaude(home: home, isExec: { $0.contains("/.nvm/") }, list: { _ in ["v9.1.0", "v24.13.0", "v22.13.1", "system"] })
      == "/home/o/.nvm/versions/node/v24.13.0/bin/claude")
  check("claude: none", AppPaths.findClaude(home: home, isExec: { _ in false }, list: { _ in ["v24.13.0"] }) == nil)

  // Which watcher this install runs, and which running one is ours.
  let mine = repo + "/mac/W.app/Contents/MacOS/W"
  func spec(_ mode: AppMode, _ data: String, _ r: String? = repo) -> WatcherSpec? {
    AppPaths.watcherSpec(mode: mode, dataRoot: data, repo: r, bundlePath: "/A.app", name: "W", config: data + "/config/bot.json", enabled: true)
  }
  let devW = spec(.dev, repo), bundledW = spec(.bundled, support, nil)
  check("watcher: the checkout's own, started as always (no arguments)", devW?.exe == mine && devW?.args == [] && devW?.dataRoot == repo)
  check("watcher: a dev copy with its data elsewhere (or no checkout) runs none", spec(.dev, "/tmp/x") == nil && spec(.dev, repo, nil) == nil)
  check("watcher: a shared build's own, told its data root and config",
    bundledW?.exe == "/A.app/Contents/Helpers/W.app/Contents/MacOS/W" && bundledW?.args == ["--data-root", support, "--config", support + "/config/bot.json"])
  check("watcher: its exact path is ours", sameExecutable(mine, canonicalPath(mine)))
  check("watcher: the same name in another install is not", !sameExecutable("/Applications/X.app/Contents/Helpers/W.app/Contents/MacOS/W", mine))
  check("watcher: without --data-root it runs for the folder its app sits in", watcherDataRoot([mine], exe: mine) == repo)
  if let d = devW, let s = bundledW {
    check("watcher args: the checkout's (no --data-root) is that checkout's only",
      isOurWatcher(exe: mine, args: [mine], d) && !isOurWatcher(exe: mine, args: [mine, "--data-root", "/tmp/x"], d))
    check("watcher args: a shared build's matches its own data root only",
      isOurWatcher(exe: s.exe, args: [s.exe, "--data-root", support], s) && !isOurWatcher(exe: s.exe, args: [s.exe], s)
        && !isOurWatcher(exe: s.exe, args: [s.exe, "--data-root", "/elsewhere"], s))
    check("watcher args: unreadable arguments or another executable never count",
      !isOurWatcher(exe: mine, args: nil, d) && !isOurWatcher(exe: s.exe, args: [s.exe], d))
  }
  let me = exePath(getpid()) ?? ""
  let found = pids(exe: me)
  check("process scan by exact path (\(found.count))", found.contains(getpid()) && found.allSatisfy { exePath($0) == me } && pids(exe: me + "x").isEmpty)

  // ownerProfileFiles with a style file and owner-preferences.md: the ten files, ids and titles as the editor has them.
  let docs = DocFile.list(data: repo, profileFiles: ["~/style.md", "~/repo/profile/owner-preferences.md"], home: home, config: config)
  let k = repo + "/workspace/knowledge"
  let ten: [DocFile] = [
    DocFile(id: "rules", title: "답변 규칙", path: repo + "/workspace/AGENTS.md", group: "규칙", access: .edit, applies: "다음 답변부터 반영", saveKey: "agents"),
    DocFile(id: "preferences", title: "내 선호", path: repo + "/profile/owner-preferences.md", group: "내 정보", access: .edit,
      applies: "봇이 15분 안에 답변 자료로 옮기면 반영", saveKey: "profile:owner-preferences.md"),
    DocFile(id: "style", title: "말투·결정 원본", path: home + "/style.md", group: "내 정보", access: .edit,
      applies: "봇이 15분 안에 답변 자료로 옮기면 반영", saveKey: "profile:style.md"),
    DocFile(
      id: "decisions", title: "팀 결정", path: k + "/decisions.md", group: "봇이 쓰는 문서",
      access: .shared("봇이 채널 결정을 정리할 때 파일을 다시 써요 · 정리 중에는 저장을 막아요"), applies: "다음 답변부터 반영", saveKey: "decisions"),
    DocFile(
      id: "chat-decisions", title: "대화에서 나온 결정", path: k + "/owner-chat-decisions.md", group: "봇이 쓰는 문서",
      access: .shared("봇이 내 Claude 대화에서 찾은 결정을 30분마다 뒤에 덧붙여요"), applies: "다음 답변부터 반영", saveKey: "chat-decisions"),
    DocFile(id: "voice", title: "말투 요약", path: k + "/owner-voice.md", group: "봇이 쓰는 문서", access: .readOnly("봇이 기억을 정리할 때마다 새로 만들어요"), applies: ""),
    DocFile(id: "learned", title: "배운 것", path: k + "/owner-learned.md", group: "봇이 쓰는 문서", access: .readOnly("봇이 기억을 정리할 때마다 새로 만들어요"), applies: ""),
    DocFile(id: "reviews", title: "리뷰 기록", path: k + "/reviews.md", group: "봇이 쓰는 문서", access: .readOnly("리뷰가 끝날 때마다 봇이 새로 만들어요"), applies: ""),
    DocFile(id: "sessions", title: "작업 기록", path: k + "/owner-sessions.md", group: "봇이 쓰는 문서", access: .readOnly("봇이 내 작업 세션을 정리할 때마다 새로 만들어요 (설정 › 작업 기록)"), applies: ""),
    DocFile(id: "config", title: "설정 원본 (JSON)", path: config, group: "설정", access: .edit, applies: "채널 설정 등 일부는 바로, 나머지는 봇이 쉴 때 다시 시작하며 반영"),
  ]
  check("docs: a style file and owner-preferences.md give the ten files (작업 기록 included)", docs == ten)
  check("docs: 작업 기록 kept for the owner only lives in the state folder",
    DocFile.list(data: "/d", profileFiles: nil, home: home, config: "/d/c.json", sessionsAudience: "owner").first { $0.id == "sessions" }?.path == "/d/state/session-memory/owner-sessions.md")
  let fresh = DocFile.list(data: "/d r", profileFiles: nil, home: home, config: "/d r/config/bot.json")
  check("docs: a new install's files are in its data root",
    fresh.map(\.id) == ["rules", "preferences", "decisions", "chat-decisions", "voice", "learned", "reviews", "sessions", "config"]
      && fresh[0].path == "/d r/workspace/AGENTS.md" && fresh[1].path == "/d r/profile/owner-preferences.md")
  let extra = DocFile.list(data: "/d", profileFiles: ["/d/profile/owner-preferences.md", "~/notes/me.md", "~/notes/two.md"], home: home, config: "/d/c.json")
  check("docs: other profile files listed once, by name (the first is the style source)",
    extra.filter { $0.group == "내 정보" }.map(\.path) == ["/d/profile/owner-preferences.md", "/home/o/notes/me.md", "/home/o/notes/two.md"]
      && extra.first { $0.path == "/home/o/notes/me.md" }?.id == "style" && extra.first { $0.path == "/home/o/notes/two.md" }?.saveKey == "profile:two.md")
  swiftBotSelftest(check)
}
#endif
