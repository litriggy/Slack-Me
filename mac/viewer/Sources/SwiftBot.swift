// The Swift bot (slackme-bot) beside the TypeScript one (plan §1): which engine an install runs, how the app starts it
// and its save tool (slackme-save), which running process counts as a bot, and the files only the Swift bot writes
// (state/backends.json, state/session-memory.json). A config/bot-launch.json without "engine" means node: the rollback
// path, exactly as before. Everything here is pure (every input passed in) so --selftest pins it.

import Foundation

enum BotEngine: String { case node, swift }

/// The process is a bot: node with src/poll.ts on its command line (./src/…, absolute paths), or slackme-bot running
/// (no command, or `run`; `--data-root <dir>` may stand anywhere, as slackme-bot reads it); `slackme-bot ask …` and other
/// one-off commands are not.
func isBotProcess(exe: String?, args: [String]?) -> Bool {
  guard let exe else { return false }
  switch (exe as NSString).lastPathComponent {
  case "node": return args?.contains(where: { $0.contains("src/poll.ts") }) == true
  case "slackme-bot":
    guard let args else { return false }
    var rest = Array(args.dropFirst())
    while let i = rest.firstIndex(where: { $0 == "--data-root" || $0.hasPrefix("--data-root=") }) {
      rest.removeSubrange(i..<min(rest.count, rest[i] == "--data-root" ? i + 2 : i + 1))
    }
    return rest.first.map { $0 == "run" } ?? true
  default: return false
  }
}

/// An executable a bot runs as (poll.pid naming anything else is a stale pid reused by another program).
func isBotExecutable(_ exe: String?) -> Bool {
  guard let exe else { return false }
  return ["node", "slackme-bot"].contains((exe as NSString).lastPathComponent)
}

enum SwiftBot {
  /// Bundled: slackme-bot when the app carries it, else node. Dev: bot-launch.json "engine": "swift", else node.
  static func engine(mode: AppMode, bundledBot: String?, devLaunch: BotLaunch?) -> BotEngine {
    switch mode {
    case .bundled: return bundledBot != nil ? .swift : .node
    case .dev: return devLaunch?.engine == "swift" ? .swift : .node
    }
  }

  /// slackme-bot's command: [bin, "run", "--data-root", <data root>] in the code root, with the bot's environment,
  /// SLACKME_CODE_ROOT and SLACKME_DATA_ROOT. The data root is always named, dev too (the checkout's own data included):
  /// slackme-bot run refuses to start without one, so it never falls back to its code root, and on the command line it is
  /// what a takeover reads to tell whose bot a process is (another process's environment is not always readable).
  /// "run" stays argv[1]. nil: no binary.
  static func botCommand(
    mode: AppMode, codeRoot: String?, dataRoot: String, base: [String: String], bundledBot: String?, devLaunch: BotLaunch?,
    claude: String?, home: String, isExecutable: (String) -> Bool
  ) -> NodeCommand? {
    guard let codeRoot, let bin = binary(mode: mode, bundledBot: bundledBot, devLaunch: devLaunch), isExecutable(bin) else { return nil }
    let env = environment(mode: mode, codeRoot: codeRoot, dataRoot: dataRoot, base: base, bin: bin, devLaunch: devLaunch, claude: claude, home: home)
    return NodeCommand(argv: [bin, "run", "--data-root", dataRoot], cwd: codeRoot, env: env, note: nil)
  }

  /// slackme-save beside slackme-bot, run the same way. nil: none there.
  static func saveCommand(
    mode: AppMode, codeRoot: String?, dataRoot: String, base: [String: String], bundledBot: String?, devLaunch: BotLaunch?,
    claude: String?, home: String, isExecutable: (String) -> Bool
  ) -> NodeCommand? {
    guard let codeRoot, let bin = binary(mode: mode, bundledBot: bundledBot, devLaunch: devLaunch) else { return nil }
    let save = (bin as NSString).deletingLastPathComponent + "/slackme-save"
    guard isExecutable(save) else { return nil }
    return NodeCommand(argv: [save], cwd: codeRoot, env: environment(mode: mode, codeRoot: codeRoot, dataRoot: dataRoot, base: base, bin: bin, devLaunch: devLaunch, claude: claude, home: home), note: nil)
  }

  /// `slackme-bot onboard <sub> --data-root <data root>` (status, discover, login: the setup page's), run like the bot
  /// (same binary, code root and environment). nil without the Swift engine or its binary: the node bot has no such
  /// command, and the setup page then offers the manual path only.
  static func onboardCommand(
    _ sub: String, engine: BotEngine, mode: AppMode, codeRoot: String?, dataRoot: String, base: [String: String], bundledBot: String?,
    devLaunch: BotLaunch?, claude: String?, home: String, isExecutable: (String) -> Bool
  ) -> NodeCommand? {
    guard engine == .swift, let codeRoot, let bin = binary(mode: mode, bundledBot: bundledBot, devLaunch: devLaunch), isExecutable(bin) else { return nil }
    let env = environment(mode: mode, codeRoot: codeRoot, dataRoot: dataRoot, base: base, bin: bin, devLaunch: devLaunch, claude: claude, home: home)
    return NodeCommand(argv: [bin, "onboard", sub, "--data-root", dataRoot], cwd: codeRoot, env: env, note: nil)
  }

  static func binary(mode: AppMode, bundledBot: String?, devLaunch: BotLaunch?) -> String? {
    switch mode {
    case .bundled: return bundledBot
    case .dev: return devLaunch?.bin.flatMap { $0.isEmpty ? nil : $0 }
    }
  }

  static func environment(
    mode: AppMode, codeRoot: String, dataRoot: String, base: [String: String], bin: String, devLaunch: BotLaunch?, claude: String?, home: String
  ) -> [String: String] {
    var env: [String: String]
    switch mode {
    case .bundled: env = botEnvironment(base, path: AppPaths.bundledPATH(node: bin, claude: claude, home: home))
    case .dev: env = botEnvironment(base, path: devLaunch?.path ?? BotLaunch.defaultPath(home: home))
    }
    env[AppPaths.dataRootKey] = dataRoot
    env["SLACKME_CODE_ROOT"] = codeRoot
    return env
  }

  /// What is missing when no bot command could be made (the supervisor's and the editor's message).
  static func missing(engine: BotEngine, mode: AppMode, codeRoot: String?, save: Bool) -> String {
    if codeRoot == nil { return save ? "봇 코드를 찾지 못했어요 · 앱을 다시 받아 주세요" : "봇 코드 (src/poll.ts)" }
    switch (engine, mode) {
    case (.swift, .bundled): return save ? "앱 안의 slackme-save를 찾지 못했어요 · 앱을 다시 받아 주세요" : "slackme-bot (Contents/MacOS)"
    case (.swift, .dev): return save ? "slackme-save를 찾지 못했어요 (config/bot-launch.json bin 옆)" : "slackme-bot (config/bot-launch.json bin)"
    case (.node, .bundled): return save ? "앱 안의 node를 찾지 못했어요 · 앱을 다시 받아 주세요" : "node (Contents/MacOS/node)"
    case (.node, .dev): return save ? "node를 찾지 못했어요 (config/bot-launch.json)" : "node (config/bot-launch.json, ~/.nvm, Homebrew)"
    }
  }
}

// MARK: - state/backends.json (`slackme-bot doctor`, agent A)

/// One model CLI as `slackme-bot doctor` found it. v1 (agent A): {"v":1,"checkedAt":"<ISO>","claude":{…},"codex":{…},
/// "agy":{…}}, each flat: state "ok" | "missing" | "not_runnable", path, source, version (first line of --version),
/// problem (why it does not run), login "logged_in" | "logged_out" | "unknown", loginMethod, use, roles, sandboxAuth.
/// Read leniently: keys may be added, and other spellings (a "backends" list or object, runnable, loggedIn, error) read too.
struct BackendInfo: Equatable {
  var id: String
  /// "ok" | "missing" | "not_runnable".
  var state: String
  var path: String?
  var version: String?
  var problem: String?
  /// nil: unknown.
  var loggedIn: Bool?
  var loginMethod: String?

  /// "2.1.346 · 로그인됨", "실행 안 됨", "없음".
  var summary: String {
    switch state {
    case "missing": return "없음"
    case "not_runnable": return "실행 안 됨"
    default:
      var parts = [version.flatMap { $0.split(separator: " ").first.map(String.init) } ?? "버전 모름"]
      if loggedIn == true { parts.append("로그인됨") } else if loggedIn == false { parts.append("로그인 안 됨") }
      return parts.joined(separator: " · ")
    }
  }
}

struct BackendsFile: Equatable {
  var backends: [BackendInfo]
  var checkedAt: Double?

  static func parse(_ data: Data) -> BackendsFile? {
    guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
    func one(_ id: String, _ v: Any) -> BackendInfo? {
      guard let o = v as? [String: Any] else { return nil }
      let path = (o["path"] as? String) ?? (o["bin"] as? String)
      let version = o["version"] as? String
      let state: String
      switch (o["state"] as? String) ?? (o["status"] as? String) {
      case "ok", "found", "runnable": state = "ok"
      case "missing", "not-found", "notFound", "absent", "none": state = "missing"
      case "not_runnable", "not-runnable", "notRunnable", "unrunnable": state = "not_runnable"
      default:
        if let r = o["runnable"] as? Bool { state = r ? "ok" : "not_runnable" } else { state = path == nil && version == nil ? "missing" : "ok" }
      }
      var b = BackendInfo(id: (o["id"] as? String) ?? id, state: state, path: path, version: version)
      b.problem = (o["problem"] as? String) ?? (o["error"] as? String)
      b.loginMethod = o["loginMethod"] as? String
      switch o["login"] ?? o["loggedIn"] ?? o["auth"] {
      case let l as Bool: b.loggedIn = l
      case let l as String:
        b.loggedIn = ["logged_in", "logged-in", "loggedIn", "ok", "yes", "true"].contains(l) ? true : ["logged_out", "logged-out", "no", "none", "false"].contains(l) ? false : nil
      case let l as [String: Any]:
        b.loggedIn = (l["loggedIn"] as? Bool) ?? (l["ok"] as? Bool)
        b.loginMethod = b.loginMethod ?? (l["method"] as? String) ?? (l["kind"] as? String)
      default: break
      }
      return b
    }
    let known = ["claude", "codex", "agy"]
    var list: [BackendInfo] = []
    if let a = obj["backends"] as? [Any] {
      list = a.compactMap { one(($0 as? [String: Any])?["id"] as? String ?? "?", $0) }
    } else {
      let d = (obj["backends"] as? [String: Any]) ?? obj
      list = known.compactMap { k in d[k].flatMap { one(k, $0) } }
        + d.keys.filter { !known.contains($0) && $0 != "backends" && d[$0] is [String: Any] }.sorted().compactMap { one($0, d[$0]!) }
    }
    guard !list.isEmpty else { return nil }
    let at = obj["checkedAt"] ?? obj["at"] ?? obj["updatedAt"]
    let ms = (at as? Double) ?? (at as? String).flatMap { Event.parseDate($0) }.map { $0.timeIntervalSince1970 * 1000 }
    return BackendsFile(backends: list, checkedAt: ms)
  }

  /// The 상태 page's row: Claude (the main model, plan §10.11) decides the level; the others are information.
  func row(now: Date) -> StatusRow {
    let claude = backends.first { $0.id == "claude" }
    let others = backends.filter { $0.id != "claude" }.map { "\($0.id) \($0.summary)" }
    let checked = checkedAt.map { "확인 \(ago(msDate($0), now: now))" }
    let detail = ([claude?.state == "ok" ? nil : claude?.problem] + others + [checked]).compactMap { $0 }.joined(separator: " · ")
    guard let claude else { return StatusRow(id: "backends", label: "모델 CLI", value: "claude 기록 없음", level: .warn, detail: detail) }
    let level: Level = claude.state != "ok" ? .bad : claude.loggedIn == false ? .warn : .ok
    return StatusRow(id: "backends", label: "모델 CLI", value: "claude \(claude.summary)", level: level, detail: detail)
  }
}

// MARK: - state/session-memory.json (작업 기록, plan §11; warnings per lead decision L1)

struct SessionMemoryState: Equatable {
  var lastRunAt: Double?
  var sessions: Int
  var warning: (kind: String, count: Int, at: Double?)?

  static func == (a: SessionMemoryState, b: SessionMemoryState) -> Bool {
    a.lastRunAt == b.lastRunAt && a.sessions == b.sessions && a.warning?.kind == b.warning?.kind && a.warning?.count == b.warning?.count
      && a.warning?.at == b.warning?.at
  }

  /// {"v":1,"lastRunAt":…,"sessions":{"<id>":{…}},"warning":{"kind","count","at"}}: counts and times only, never a
  /// record's text.
  static func parse(_ data: Data) -> SessionMemoryState? {
    guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
    func ms(_ v: Any?) -> Double? { (v as? Double) ?? (v as? String).flatMap { Event.parseDate($0) }.map { $0.timeIntervalSince1970 * 1000 } }
    var s = SessionMemoryState(lastRunAt: ms(obj["lastRunAt"]), sessions: (obj["sessions"] as? [String: Any])?.count ?? 0)
    if let w = obj["warning"] as? [String: Any], let kind = w["kind"] as? String {
      s.warning = (kind, (w["count"] as? Int) ?? 1, ms(w["at"]))
    }
    return s
  }

  /// "경고 · <kind> 3건 · 2시간 전", or nil.
  func warningText(now: Date) -> String? {
    guard let w = warning else { return nil }
    let when = w.at.map { " · \(ago(msDate($0), now: now))" } ?? ""
    return "경고 · \(w.kind) \(w.count)건\(when)"
  }

  func row(now: Date) -> StatusRow {
    let warn = warningText(now: now)
    return StatusRow(
      id: "sessions", label: "작업 기록", value: ago(msDate(lastRunAt), now: now), level: warn != nil ? .warn : lastRunAt == nil ? .neutral : .ok,
      detail: ([warn] + ["세션 \(sessions)개"]).compactMap { $0 }.joined(separator: " · "))
  }
}

// MARK: - AGENTS.md pointer (plan §11.F: offered, never written silently)

enum AgentsPointer {
  /// The line the answering model finds the session records by (same style as templates/AGENTS.md).
  static let line = "- `knowledge/owner-sessions.md` — 주인의 작업 세션 기록: 세션마다 결정·결과·과정 (자동 갱신, 새것이 위)."

  /// AGENTS.md with the line added (where `inserted` puts it); nil when it already names owner-sessions.md.
  static func added(to text: String) -> String? {
    text.contains("owner-sessions.md") ? nil : inserted(line, into: text)
  }

  /// Where every line the app offers for AGENTS.md goes (this one, Hub.pointerAdded's, ToolRules.guidePointerAdded's;
  /// each says itself when its line is already in): after the last `- \`knowledge/…` line, else at the end after a
  /// blank line (an empty file: the line alone).
  static func inserted(_ line: String, into text: String) -> String {
    var lines = text.components(separatedBy: "\n")
    if let i = lines.lastIndex(where: { $0.hasPrefix("- `knowledge/") }) {
      lines.insert(line, at: i + 1)
      return lines.joined(separator: "\n")
    }
    let body = text.hasSuffix("\n") || text.isEmpty ? text : text + "\n"
    return body + (body.isEmpty ? "" : "\n") + line + "\n"
  }
}

// MARK: - The claude-hooks save op's status (slackme-save, plan §11.G; SessionStart: private/knowledge-hub §3.3)

struct HooksStatus: Equatable {
  var sha: String
  var installed: Bool
  /// event → installed | other-binary | missing-binary | old | none. SessionEnd and PreCompact (session-event, 세션 기록);
  /// a bot with the knowledge folder adds SessionStart (session-start, 작업 참고). An older bot's reply has no SessionStart.
  var events: [String: String]
  var old: Int
  var command: String
  var binary: String
  var binaryExists: Bool
  var file: String
  var entryJSON: String
  var warnings: [String]
  /// SessionStart's own command and entry, when the reply gives them (`startCommand` / `startEntry`, or the per-event
  /// `commands` / `entries`); never made up here.
  var startCommand: String? = nil
  var startEntryJSON: String? = nil

  /// The events in the order they are shown: SessionEnd, PreCompact, SessionStart, then any other the reply names.
  static let order = ["SessionEnd", "PreCompact", "SessionStart"]
  var shownEvents: [String] { HooksStatus.order.filter { events[$0] != nil } + events.keys.filter { !HooksStatus.order.contains($0) }.sorted() }
  /// The reply knows the SessionStart hook (a bot with the knowledge folder).
  var hasStart: Bool { events["SessionStart"] != nil }

  static func json(_ v: Any?) -> String? {
    guard let v, !(v is NSNull), JSONSerialization.isValidJSONObject(v) else { return nil }
    return (try? JSONSerialization.data(withJSONObject: v, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])).map { String(decoding: $0, as: UTF8.self) }
  }

  static func parse(_ reply: [String: Any]) -> HooksStatus? {
    guard reply["ok"] as? Bool == true, let sha = reply["sha"] as? String, let h = reply["hooks"] as? [String: Any] else { return nil }
    let entries = h["entries"] as? [String: Any], commands = h["commands"] as? [String: Any]
    var s = HooksStatus(
      sha: sha, installed: h["installed"] as? Bool ?? false, events: h["events"] as? [String: String] ?? [:], old: h["old"] as? Int ?? 0,
      command: h["command"] as? String ?? "", binary: h["binary"] as? String ?? "", binaryExists: h["binaryExists"] as? Bool ?? false,
      file: h["file"] as? String ?? "~/.claude/settings.json", entryJSON: json(h["entry"] ?? entries?["SessionEnd"]) ?? "",
      warnings: h["warnings"] as? [String] ?? [])
    s.startCommand = (h["startCommand"] ?? h["sessionStartCommand"] ?? commands?["SessionStart"]) as? String
    s.startEntryJSON = json(h["startEntry"] ?? h["sessionStartEntry"] ?? entries?["SessionStart"])
    return s
  }

  static func stateText(_ s: String) -> String {
    switch s {
    case "installed": return "설치됨"
    case "other-binary": return "다른 앱을 가리킴"
    case "missing-binary": return "없는 파일을 가리킴"
    case "old": return "예전 항목"  // the old jq entry, or ours under a matcher (install moves it)
    default: return "없음"
    }
  }

  /// One line for the settings row: the events the reply carries (an older bot's two, or all three).
  var summary: String {
    if installed { return "설치됨" }
    return shownEvents.map { "\($0) \(HooksStatus.stateText(events[$0] ?? "none"))" }.joined(separator: " · ")
  }

  /// "설치" when nothing of ours is there yet, else "다시 설치" (an earlier two-event install adds only SessionStart).
  var installLabel: String { events.values.contains { $0 != "none" } ? "다시 설치" : "설치" }

  /// What a save does to the file beyond our entries (slackme-save rewrites it whole, 2-space JSON).
  static let rewriteNote =
    "저장하면 이 파일을 2칸 들여쓰기로 다시 써요(내용과 키 순서는 그대로, 공백만 바뀔 수 있어요). matcher 아래 있던 봇의 훅은 예전 항목으로 보이고, 설치하면 matcher 없는 자기 항목으로 옮겨요."

  /// The exact entries install puts in: one for SessionEnd and PreCompact, and SessionStart's own when the bot has it.
  /// A SessionStart entry the reply does not give is said to be missing, never written out from here.
  var entriesText: String {
    guard hasStart else { return entryJSON }
    let start = startEntryJSON ?? "(저장 도구가 SessionStart 항목을 알려 주지 않았어요 · 설치하기 전에 다시 확인해 주세요)"
    return "SessionEnd · PreCompact:\n\(entryJSON)\n\nSessionStart:\n\(start)"
  }

  /// The install / remove confirmation, shown before anything is written: title, text (with the exact entry or
  /// command), button.
  func confirmation(_ action: String) -> (title: String, text: String, button: String) {
    let events = hasStart ? "SessionEnd·PreCompact(세션 기록)와 SessionStart(작업 참고)" : "SessionEnd와 PreCompact"
    if action == "install" {
      let replaced = old > 0 ? " (예전 항목 \(old)개는 이걸로 바꿔요)" : ""
      return (
        "Claude Code 세션 훅을 설치할까요?",
        "\(file)의 \(events)에 아래 항목을 넣어요\(replaced). 다른 훅과 설정은 그대로이고, 이전 파일은 state/edits/에 남아요.\n"
          + "\(HooksStatus.rewriteNote)\n\n\(entriesText)", "설치")
    }
    let after = hasStart ? "그 뒤의 세션은 기록되지 않고, 세션을 시작할 때 지식 폴더 안내도 없어요." : "그 뒤의 세션은 기록되지 않아요."
    let commands = [command, startCommand].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
    return (
      "Claude Code 세션 훅을 뺄까요?",
      "\(file)에서 봇의 세션 훅\(old > 0 ? "과 예전 항목" : "")만 빼요. \(after) 이전 파일은 state/edits/에 남아요.\n"
        + "\(HooksStatus.rewriteNote)\n\n\(commands)", "빼기")
  }

  /// The install button is offered only when what it writes can be shown first.
  var canInstall: Bool { !hasStart || startEntryJSON != nil || events["SessionStart"] == "installed" }
}

#if SLACKME_SELFTEST
/// The Swift-only parts of the install rules (`--selftest`). Made-up paths only.
func swiftBotSelftest(_ check: (String, Bool) -> Void) {
  let repo = "/home/o/repo", home = "/home/o", bin = "/home/o/repo/swift/.build/release/slackme-bot"
  let base = ["HOME": home, "PATH": "/old", "SLACKME_TEST_NOW": "x", "XPC_SERVICE_NAME": "v"]
  let none = try? JSONDecoder().decode(BotLaunch.self, from: Data(#"{"node":"/n/node","path":"/n:/usr/bin"}"#.utf8))
  let swift = try? JSONDecoder().decode(BotLaunch.self, from: Data(#"{"engine":"swift","bin":"/home/o/repo/swift/.build/release/slackme-bot","path":"/n:/usr/bin"}"#.utf8))
  check("bot-launch.json: no engine key is node (the rollback path)", none?.engine == nil && SwiftBot.engine(mode: .dev, bundledBot: nil, devLaunch: none) == .node)
  check("bot-launch.json: engine swift with bin, node not required", swift?.bin == bin && swift?.node == "" && SwiftBot.engine(mode: .dev, bundledBot: nil, devLaunch: swift) == .swift)
  check("bundled: slackme-bot in the app is the Swift engine, else node",
    SwiftBot.engine(mode: .bundled, bundledBot: "/A.app/Contents/MacOS/slackme-bot", devLaunch: nil) == .swift && SwiftBot.engine(mode: .bundled, bundledBot: nil, devLaunch: swift) == .node)
  let exec: (String) -> Bool = { $0.hasSuffix("/slackme-bot") || $0.hasSuffix("/slackme-save") }
  let dev = SwiftBot.botCommand(mode: .dev, codeRoot: repo, dataRoot: repo, base: base, bundledBot: nil, devLaunch: swift, claude: nil, home: home, isExecutable: exec)
  check("swift launch (dev): [bin, run, --data-root, root] in the checkout, its PATH, the code and data roots (named even when the data is the checkout)",
    dev == NodeCommand(
      argv: [bin, "run", "--data-root", repo], cwd: repo, env: ["HOME": home, "PATH": "/n:/usr/bin", "SLACKME_CODE_ROOT": repo, "SLACKME_DATA_ROOT": repo], note: nil))
  let elsewhere = SwiftBot.botCommand(mode: .dev, codeRoot: repo, dataRoot: "/d r", base: base, bundledBot: nil, devLaunch: swift, claude: nil, home: home, isExecutable: exec)
  check("swift launch (dev), data elsewhere: that data root on the command line and in the environment",
    elsewhere?.argv == [bin, "run", "--data-root", "/d r"] && elsewhere?.env["SLACKME_DATA_ROOT"] == "/d r")
  let save = SwiftBot.saveCommand(mode: .dev, codeRoot: repo, dataRoot: repo, base: base, bundledBot: nil, devLaunch: swift, claude: nil, home: home, isExecutable: exec)
  check("swift save (dev): slackme-save beside the bin, same environment (its data root in SLACKME_DATA_ROOT)",
    save?.argv == ["/home/o/repo/swift/.build/release/slackme-save"] && save?.env == dev?.env)
  check("swift launch: no binary, no command",
    SwiftBot.botCommand(mode: .dev, codeRoot: repo, dataRoot: repo, base: base, bundledBot: nil, devLaunch: swift, claude: nil, home: home, isExecutable: { _ in false }) == nil
      && SwiftBot.saveCommand(mode: .dev, codeRoot: repo, dataRoot: repo, base: base, bundledBot: nil, devLaunch: swift, claude: nil, home: home, isExecutable: { $0.hasSuffix("bot") }) == nil)
  let b = SwiftBot.botCommand(mode: .bundled, codeRoot: "/A.app/Contents/Resources/bot", dataRoot: "/d", base: base, bundledBot: "/A.app/Contents/MacOS/slackme-bot", devLaunch: nil, claude: "/home/o/.local/bin/claude", home: home, isExecutable: exec)
  check("swift launch (bundled): the app's slackme-bot, data root always (command line and environment), its folder first on PATH",
    b?.argv == ["/A.app/Contents/MacOS/slackme-bot", "run", "--data-root", "/d"] && b?.env["SLACKME_DATA_ROOT"] == "/d"
      && b?.env["SLACKME_CODE_ROOT"] == "/A.app/Contents/Resources/bot" && b?.env["PATH"]?.hasPrefix("/A.app/Contents/MacOS:/home/o/.local/bin:") == true
      && b?.env["SLACKME_TEST_NOW"] == nil)
  check("the app's own Swift launch counts as a bot (dev and bundled)",
    [dev, elsewhere, b].allSatisfy { c in c.map { isBotProcess(exe: $0.argv[0], args: $0.argv) } == true })
  check("bots: node + src/poll.ts, slackme-bot (run, --data-root anywhere)",
    isBotProcess(exe: "/n/node", args: ["/n/node", "--import", "tsx", "src/poll.ts"]) && isBotProcess(exe: bin, args: [bin])
      && isBotProcess(exe: bin, args: [bin, "run"]) && isBotProcess(exe: bin, args: [bin, "--data-root", "/d r", "run"])
      && isBotProcess(exe: bin, args: [bin, "--data-root=/d"]) && isBotProcess(exe: bin, args: [bin, "--data-root", "/d"]))
  check("not bots: a one-off slackme-bot command (with or without a data root), node elsewhere, another program",
    !isBotProcess(exe: bin, args: [bin, "ask", "x"]) && !isBotProcess(exe: bin, args: [bin, "--data-root", "/d", "ask", "x"])
      && !isBotProcess(exe: bin, args: [bin, "probe", "--data-root=/d"]) && !isBotProcess(exe: "/n/node", args: ["/n/node", "x.js"])
      && !isBotProcess(exe: "/bin/sh", args: ["sh", "src/poll.ts"]) && !isBotProcess(exe: nil, args: nil))
  check("poll.pid alive: node or slackme-bot only", isBotExecutable(bin) && isBotExecutable("/n/node") && !isBotExecutable("/usr/bin/vim"))
  func action(_ status: String) -> Look? {
    Event(id: 0, json: ["t": "2026-12-15T00:00:00.000Z", "kind": "action", "status": status, "note": "approved", "text": "Grant access"]).map(look)
  }
  check("activity: an action only recorded under shadow is 기록만, not a failure; a real failure stays red",
    action("shadow").map { $0.badge == "기록만" && $0.tone == .faint && $0.word == nil } == true && action("failed")?.tone == .bad)
  let res = "/A.app/Contents/Resources"
  check("code root: a Swift bundle without src/poll.ts is bundled",
    AppPaths.resolveCodeRoot(resources: res, repo: repo, exists: { $0 == res + "/bot/templates/config.json" || $0 == "/A.app/Contents/MacOS/slackme-bot" }) == (.bundled, res + "/bot"))

  // backends.json exactly as agent A's doctor writes it (v1).
  let doctor = BackendsFile.parse(
    Data(#"{"v":1,"checkedAt":"2023-11-14T22:13:20.000Z","claude":{"state":"ok","path":"/x/claude","source":"~/.local/bin","version":"2.1.346 (Claude Code)","problem":null,"login":"logged_in","loginMethod":"oauth","use":"main","roles":["answer"],"sandboxAuth":"oauthToken"},"codex":{"state":"not_runnable","path":"/x/codex","source":"PATH","version":null,"problem":"node 없음","login":"unknown","loginMethod":null,"use":"detect-only","roles":[]},"agy":{"state":"missing","path":null,"source":null,"version":null,"problem":null,"login":"unknown","loginMethod":null,"use":"review-a","roles":["reviewA"]}}"#.utf8))
  let row = doctor?.row(now: Date(timeIntervalSince1970: 1_700_000_060))
  check("backends.json v1: claude decides the row; the others are listed", row?.value == "claude 2.1.346 · 로그인됨" && row?.level == .ok && row?.detail == "codex 실행 안 됨 · agy 없음 · 확인 1분 전")
  let broken = BackendsFile.parse(Data(#"{"v":1,"claude":{"state":"not_runnable","path":"/x/claude","version":null,"problem":"실행 권한 없음","login":"unknown"}}"#.utf8))
  check("backends.json v1: claude not runnable is bad, with its reason", broken?.row(now: Date()).level == .bad && broken?.row(now: Date()).detail == "실행 권한 없음")
  let loggedOut = BackendsFile.parse(Data(#"{"v":1,"claude":{"state":"ok","path":"/x/claude","version":"2.1.346","login":"logged_out"}}"#.utf8))
  check("backends.json v1: logged out warns", loggedOut?.row(now: Date()).level == .warn && loggedOut?.row(now: Date()).value == "claude 2.1.346 · 로그인 안 됨")
  check("backends.json: other spellings still read; no backend is no file",
    BackendsFile.parse(Data(#"{"backends":[{"id":"claude","runnable":false}]}"#.utf8))?.row(now: Date()).level == .bad && BackendsFile.parse(Data("[]".utf8)) == nil
      && BackendsFile.parse(Data(#"{"v":1}"#.utf8)) == nil)

  let mem = SessionMemoryState.parse(Data(#"{"v":1,"lastRunAt":1700000000000,"sessions":{"a":{"record":{"title":"never read"}},"b":{}},"warning":{"kind":"egress","count":3,"at":1700000000000}}"#.utf8))
  let memRow = mem?.row(now: Date(timeIntervalSince1970: 1_700_003_600))
  check("session-memory.json: last run, session count, the warning", memRow?.value == "1시간 전" && memRow?.level == .warn && memRow?.detail == "경고 · egress 3건 · 1시간 전 · 세션 2개")
  check("session-memory.json: no warning, no level beyond ok", SessionMemoryState.parse(Data(#"{"lastRunAt":1700000000000,"sessions":{}}"#.utf8))?.row(now: Date(timeIntervalSince1970: 1_700_000_000)).level == .ok)

  // health.json's `withheld` (the Swift bot's post gate held a live post back; mode stays live).
  func board(_ extra: String) -> StatusBoard {
    let json = #"{"pid":7,"mode":"live","startedAt":1700000000000,"updatedAt":1700007190000,"failures":[],"signals":{"count":0},"tick":{"streak":0,"okAt":1700007100000},"cfg":{"poll":{"daySec":180,"nightSec":900,"dayMaxSec":300,"dayStartHour":8,"dayEndHour":23},"repoRefreshIntervalSec":900,"repoMaxAgeSec":300,"answerTimeoutSec":360,"knowledgeIntervalSec":1800,"reviewApprovalTtlHours":24,"reviewTimeoutMin":25}"#
    var f = Files()
    f.health = try? JSONDecoder().decode(Health.self, from: Data((json + extra + "}").utf8))
    return statusBoard(f, Probe(pollerPid: 7, pollerAlive: true, watcherAlive: true, signalAuth: true), [], now: Date(timeIntervalSince1970: 1_700_007_200), cal: .current, practiceOK: false)
  }
  let held = board(#","withheld":{"since":1700000000000,"reason":"가드 확인 전이라 보내지 않음"}"#)
  let heldRow = held.rows.first { $0.id == "withheld" }
  check("health withheld: a warning row with since when and why, and the overall word says 지연",
    heldRow?.value == "보류 중 · 2시간 전부터" && heldRow?.level == .warn && heldRow?.detail == "가드 확인 전이라 보내지 않음 · 보내려던 글은 state/shadow.log"
      && held.overallText == "지연")
  check("health without withheld (and the TS bot's health.json): no such row, 정상",
    board("").rows.contains { $0.id == "withheld" } == false && board("").overallText == "정상")

  let tpl = "# 작업 공간 안내\n\n- `repos/` — 레포.\n- `knowledge/decisions.md` — 팀 결정.\n- `knowledge/reviews.md` — 리뷰.\n\n끝.\n"
  check("AGENTS.md pointer: after the knowledge lines, once",
    AgentsPointer.added(to: tpl) == "# 작업 공간 안내\n\n- `repos/` — 레포.\n- `knowledge/decisions.md` — 팀 결정.\n- `knowledge/reviews.md` — 리뷰.\n\(AgentsPointer.line)\n\n끝.\n"
      && AgentsPointer.added(to: AgentsPointer.added(to: tpl)!) == nil)
  check("AGENTS.md pointer: at the end without a knowledge list", AgentsPointer.added(to: "규칙") == "규칙\n\n\(AgentsPointer.line)\n" && AgentsPointer.added(to: "") == "\(AgentsPointer.line)\n")

  let hooks = HooksStatus.parse([
    "ok": true, "sha": "s1",
    "hooks": ["installed": false, "events": ["SessionEnd": "old", "PreCompact": "missing-binary"], "old": 1, "command": "'/b' session-event --data-root '/d' || true", "binary": "/b", "binaryExists": true, "entry": ["hooks": [["type": "command"]]]],
  ])
  check("claude-hooks status: decoded, said per event", hooks?.summary == "SessionEnd 예전 항목 · PreCompact 없는 파일을 가리킴" && hooks?.sha == "s1" && hooks?.entryJSON.contains("\"type\" : \"command\"") == true)
  check("claude-hooks status: a failed reply is none", HooksStatus.parse(["ok": false, "error": "x"]) == nil)
  let install = hooks?.confirmation("install"), remove = hooks?.confirmation("remove")
  check("claude-hooks confirmation: both say the file is rewritten (2-space, content and key order kept) and where a hook under a matcher goes",
    [install?.text, remove?.text].allSatisfy { $0?.contains(HooksStatus.rewriteNote) == true }
      && ["2칸 들여쓰기", "내용과 키 순서는 그대로", "matcher 없는 자기 항목으로 옮겨요"].allSatisfy { HooksStatus.rewriteNote.contains($0) })
  check("claude-hooks confirmation: install shows the exact entry and the old count, remove the command",
    install?.button == "설치" && install?.text.contains("예전 항목 1개는 이걸로 바꿔요") == true && install?.text.hasSuffix(hooks?.entryJSON ?? "-") == true
      && remove?.button == "빼기" && remove?.text.contains("봇의 세션 훅과 예전 항목만 빼요") == true && remove?.text.hasSuffix(hooks?.command ?? "-") == true)
  check("claude-hooks: an older bot's reply (no SessionStart) stays two events and installs as before",
    hooks?.hasStart == false && hooks?.shownEvents == ["SessionEnd", "PreCompact"] && hooks?.canInstall == true && hooks?.installLabel == "다시 설치"
      && install?.text.contains("SessionEnd와 PreCompact에") == true)

  // A bot with the knowledge folder: SessionStart (session-start) beside the two session-event entries.
  let ev = "'/b' session-event --data-root '/d' || true", st = "'/b' session-start --data-root '/d' || true"
  func three(_ extra: [String: Any], start: String = "none") -> HooksStatus? {
    var h: [String: Any] = [
      "installed": false, "events": ["SessionEnd": "installed", "PreCompact": "installed", "SessionStart": start], "old": 0, "command": ev,
      "binary": "/b", "binaryExists": true, "entry": ["hooks": [["type": "command", "command": ev, "timeout": 5]]],
    ]
    h.merge(extra) { _, b in b }
    return HooksStatus.parse(["ok": true, "sha": "s2", "hooks": h])
  }
  let withStart = three(["startCommand": st, "startEntry": ["hooks": [["type": "command", "command": st, "timeout": 5]]]])
  let add = withStart?.confirmation("install"), drop = withStart?.confirmation("remove")
  check("claude-hooks + SessionStart: said per event in order; an earlier two-event install is not installed and offers 다시 설치",
    withStart?.summary == "SessionEnd 설치됨 · PreCompact 설치됨 · SessionStart 없음" && withStart?.installed == false && withStart?.installLabel == "다시 설치"
      && withStart?.canInstall == true
      && HooksStatus.parse(["ok": true, "sha": "x", "hooks": ["events": ["SessionEnd": "none", "PreCompact": "none", "SessionStart": "none"]]])?.installLabel == "설치")
  check("claude-hooks + SessionStart: install shows both exact entries (SessionStart's last), remove both commands",
    add?.text.contains("SessionEnd·PreCompact(세션 기록)와 SessionStart(작업 참고)에") == true && add?.text.contains(withStart?.entryJSON ?? "-") == true
      && add?.text.hasSuffix(withStart?.startEntryJSON ?? "-") == true && withStart?.startEntryJSON?.contains("session-start") == true
      && drop?.text.hasSuffix("\(ev)\n\(st)") == true && drop?.text.contains("지식 폴더 안내도 없어요") == true)
  let perEvent = HooksStatus.parse([
    "ok": true, "sha": "s3",
    "hooks": [
      "installed": true, "events": ["SessionEnd": "installed", "PreCompact": "installed", "SessionStart": "installed"], "command": ev,
      "entries": ["SessionEnd": ["hooks": [["command": ev]]], "SessionStart": ["hooks": [["command": st]]]], "commands": ["SessionStart": st],
    ],
  ])
  check("claude-hooks + SessionStart: per-event entries and commands read too; all three ours is 설치됨",
    perEvent?.summary == "설치됨" && perEvent?.entryJSON.contains("session-event") == true && perEvent?.startEntryJSON?.contains("session-start") == true
      && perEvent?.startCommand == st)
  let unshown = three([:])
  check("claude-hooks + SessionStart: no SessionStart entry in the reply → install is held back, never made up",
    unshown?.canInstall == false && unshown?.confirmation("install").text.contains("알려 주지 않았어요") == true && three([:], start: "installed")?.canInstall == true)
}
#endif
