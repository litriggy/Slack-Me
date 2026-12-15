// 처음 설정: what the window shows while the data root has no config yet (a shared build's first run). The app writes
// nothing itself: scripts/app-save.ts "init" makes the bot's config and .env from the bot's template (it refuses to
// overwrite a config) and "secret" puts the Claude token into .env (never echoed back; the app holds it only until it is
// saved). Then a shared build adds itself to the login items and the supervisor starts the bot, in 연습 모드.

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

@MainActor
final class SetupModel: ObservableObject {
  @Published var name = ""
  @Published var role = ""
  @Published var pronoun = "they"
  @Published var slackId = ""
  @Published var channels = ""
  @Published var repos = SetupModel.presetRepos()
  /// Only in this field until "secret" is sent.
  @Published var token = ""
  @Published private(set) var claude: SetupCheck?
  @Published private(set) var node: SetupCheck?
  @Published private(set) var checking = false
  @Published private(set) var busy: String?
  @Published private(set) var error: String?
  /// While 시작's requests run (the page stays until they have all answered).
  @Published private(set) var active = false
  /// Another install's bot already runs on this Mac (this one runs none before setup): setting up the same person again
  /// would answer twice.
  let otherBotRunning = !runningBots().isEmpty
  weak var supervisor: Supervisor?
  /// Once the config exists, token saved or not; with the (scrubbed) reason when the token step failed.
  var onDone: ((_ tokenError: String?) -> Void)?

  /// <code root>/templates/team-preset.json {"repos": […]}: the team's repo list, prefilled.
  nonisolated static func presetRepos() -> String {
    guard let root = AppPaths.codeRoot, let d = try? Data(contentsOf: URL(fileURLWithPath: root).appendingPathComponent("templates/team-preset.json")),
      let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let r = j["repos"] as? [Any]
    else { return "" }
    return r.compactMap { $0 as? String }.joined(separator: "\n")
  }

  // MARK: - Input (pure, --selftest)

  struct Channel: Equatable {
    let id: String
    let name: String
  }

  /// One channel per line: a Slack link (…/archives/C…, a message link, the web client's …/client/T…/C…) or a bare
  /// C…/G… id, then optionally its name. The first workspace link gives the workspace address.
  nonisolated static func parseChannels(_ text: String) -> (channels: [Channel], workspaceUrl: String?, error: String?) {
    var out: [Channel] = []
    var workspace: String?
    for (i, raw) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
      let line = raw.trimmingCharacters(in: .whitespaces)
      if line.isEmpty { continue }
      let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
      var id = parts[0]
      if let u = URL(string: parts[0]), u.scheme == "https", let host = u.host?.lowercased() {
        let c = u.pathComponents
        if let a = c.firstIndex(of: "archives"), a + 1 < c.count {
          id = c[a + 1]
        } else if let a = c.firstIndex(of: "client"), a + 2 < c.count {
          id = c[a + 2]
        }
        if workspace == nil, let w = workspaceURL(host: host) { workspace = w }
      }
      guard id.range(of: "^[CG][A-Z0-9]{6,}$", options: .regularExpression) != nil else {
        return ([], nil, "채널 \(i + 1)번째 줄을 알아보지 못했어요 · 채널 링크나 C로 시작하는 ID를 넣어 주세요")
      }
      var name = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
      if name.hasPrefix("#") { name.removeFirst() }
      if !out.contains(where: { $0.id == id }) { out.append(Channel(id: id, name: name.isEmpty ? id : name)) }
    }
    return (out, out.isEmpty ? nil : workspace, nil)
  }

  /// A workspace link's address in the shape app-save.ts accepts (https:// + team or team.enterprise under Slack's
  /// domain); nil for Slack's web client and anything else. Matched by the domain's labels: no address is written out.
  nonisolated static func workspaceURL(host: String) -> String? {
    let l = host.lowercased().split(separator: ".").map(String.init)
    guard l.count == 3 || (l.count == 4 && l[1] == "enterprise"), Array(l.suffix(2)) == ["slack", "com"], l[0] != "app",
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

  // MARK: - 시작

  func start() {
    guard busy == nil else { return }
    error = nil
    let who = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !who.isEmpty else { return error = "이름을 넣어 주세요" }
    guard let member = SetupModel.memberId(slackId) else { return error = "Slack 멤버 ID를 확인해 주세요 · U로 시작하는 ID예요" }
    let ch = SetupModel.parseChannels(channels)
    if let e = ch.error { return error = e }
    let rp = SetupModel.parseRepos(repos)
    if let e = rp.error { return error = e }
    let secret = token.filter { !$0.isWhitespace }
    guard !secret.isEmpty else { return error = "Claude 토큰을 붙여 넣어 주세요" }
    var principal: [String: Any] = ["name": who, "pronoun": pronoun]
    let r = role.trimmingCharacters(in: .whitespacesAndNewlines)
    if !r.isEmpty { principal["role"] = r }
    var op: [String: Any] = ["kind": "init", "principal": principal, "slackUserId": member, "postMode": "shadow"]
    if !ch.channels.isEmpty { op["channels"] = ch.channels.map { ["id": $0.id, "name": $0.name] } }
    if !rp.repos.isEmpty { op["repos"] = rp.repos }
    if let w = ch.workspaceUrl { op["workspaceUrl"] = w }
    // init refuses to overwrite a config: a 시작 never silently skips it, whatever is on disk.
    active = true
    setupInProgress = true
    busy = "설정 만드는 중…"
    BotScript.run(op) { [weak self] reply in
      guard let self else { return }
      guard reply["ok"] as? Bool == true else {
        self.active = false
        setupInProgress = false
        return self.fail(reply["error"] as? String ?? "설정을 만들지 못했어요", secret)
      }
      self.saveToken(SetupModel.tokenKey(secret), secret)
    }
  }

  /// The config exists now, so setup ends whatever this answers: a token that did not save is asked for again on the
  /// dashboard (banner → 설정 › 나 › Claude 토큰), never by stranding this page.
  private func saveToken(_ key: String, _ secret: String) {
    busy = "토큰 저장 중…"
    token = ""  // out of the field once it is sent, saved or not
    BotScript.run(["kind": "secret", "key": key, "value": secret]) { [weak self] reply in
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
    if AppPaths.mode == .bundled, !AppPaths.translocated { _ = try? SMAppService.mainApp.register() }
    AppConfig.invalidate()
    onDone?(tokenError)
    supervisor?.kick()
  }

  // MARK: - 점검

  /// The claude CLI and node, run off the main thread (claude --version can take seconds).
  func runChecks() {
    guard !checking else { return }
    checking = true
    let cmd = AppPaths.command("src/poll.ts")
    let env = cmd?.env ?? ProcessInfo.processInfo.environment
    let (claudePath, nodePath, bundled) = (AppPaths.claude(), cmd?.argv.first, AppPaths.mode == .bundled)
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let c = SetupModel.checkClaude(claudePath, env: env)
      let n = SetupModel.checkNode(nodePath, env: env, bundled: bundled)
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

/// Whether a dotenv file gives CLAUDE_CODE_OAUTH_TOKEN or ANTHROPIC_API_KEY a non-empty value, by dotenv's rules (the bot
/// loads it with dotenv): optional `export`, spaces around =, quotes stripped, an unquoted # starts a comment, the last
/// line for a key wins. Only emptiness is looked at: no value is copied out, kept or shown, and the bytes read are
/// zeroed before they are freed. The app never writes .env (app-save.ts "secret" does).
func claudeTokenSet(_ envFile: String) -> Bool {
  guard var data = FileManager.default.contents(atPath: envFile) else { return false }
  defer { data.resetBytes(in: 0..<data.count) }
  let keys = [Array("CLAUDE_CODE_OAUTH_TOKEN".utf8), Array("ANTHROPIC_API_KEY".utf8)]
  let export = Array("export".utf8)
  var last: [Bool?] = [nil, nil]
  data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
    let b = raw.bindMemory(to: UInt8.self)
    func blank(_ c: UInt8) -> Bool { c == 0x20 || c == 0x09 || c == 0x0D }
    var i = 0
    while i < b.count {
      var end = i
      while end < b.count && b[end] != 0x0A { end += 1 }
      var s = i
      while s < end && blank(b[s]) { s += 1 }
      if end - s > export.count, b[s..<s + export.count].elementsEqual(export), blank(b[s + export.count]) {
        s += export.count
        while s < end && blank(b[s]) { s += 1 }
      }
      for (k, key) in keys.enumerated() where end - s > key.count && b[s..<s + key.count].elementsEqual(key) {
        var v = s + key.count
        while v < end && blank(b[v]) { v += 1 }
        guard v < end, b[v] == UInt8(ascii: "=") else { continue }  // a longer key (…_OLD) or no value at all
        v += 1
        while v < end && blank(b[v]) { v += 1 }
        if v < end, [UInt8(ascii: "\""), UInt8(ascii: "'"), UInt8(ascii: "`")].contains(b[v]) {
          var c = v + 1
          while c < end && b[c] != b[v] { c += 1 }
          last[k] = c > v + 1
        } else {
          var c = v
          while c < end && b[c] != UInt8(ascii: "#") { c += 1 }
          while c > v && blank(b[c - 1]) { c -= 1 }
          last[k] = c > v
        }
      }
      i = end + 1
    }
  }
  return last.contains(true)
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

/// The whole window while setting up: one column of the Settings page's rows, then 점검 and 시작.
struct SetupPage: View {
  @Environment(\.palette) var p
  @ObservedObject var s: SetupModel
  var snapshot = false
  var body: some View {
    if snapshot {
      form.background(p.appShell)  // its own height: the snapshot is as tall as the page
    } else {
      ScrollView { form }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(p.appShell)
        .onAppear { if s.claude == nil { s.runChecks() } }
    }
  }

  var form: some View {
    VStack(alignment: .leading, spacing: 24) {
      VStack(alignment: .leading, spacing: 10) {
        HStack(spacing: 10) {
          Text(String(AppInfo.name.prefix(1))).font(.system(size: 15, weight: .semibold)).foregroundStyle(p.fg)
            .frame(width: 32, height: 32)
            .background(p.surface, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(p.surfaceBorder, lineWidth: 1))
          Text("\(AppInfo.name) 시작하기").font(.system(size: 20, weight: .semibold)).foregroundStyle(p.fg)
        }
        Text("이 맥에서 내 이름으로 Slack에 답하는 봇을 돌려요. 처음에는 연습 모드라 답을 쓰기만 하고 보내지 않아요.")
          .font(TS.body).foregroundStyle(p.mutedFg).fixedSize(horizontal: false, vertical: true)
        if s.otherBotRunning {
          HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle").font(.system(size: 12)).foregroundStyle(p.warning)
            Text("이 맥에서 다른 \(AppInfo.name) 봇이 돌고 있어요. 같은 사람으로 또 설정하면 답이 두 번 갈 수 있어요.")
              .font(TS.caption).foregroundStyle(p.warning).fixedSize(horizontal: false, vertical: true)
          }
        }
      }
      group("나", "봇이 누구로 답하는지") {
        SetupRow(label: "이름", help: "봇이 이 이름으로 답해요") { SetupField(text: $s.name, placeholder: "홍길동") }
        Hairline()
        SetupRow(label: "역할 한 줄", help: "봇이 나를 소개할 때 써요", optional: true) { SetupField(text: $s.role, placeholder: "백엔드 엔지니어") }
        Hairline()
        SetupRow(label: "호칭", help: "봇이 나를 가리킬 때") { Seg(items: [("he", "그"), ("she", "그녀"), ("they", "they")], selection: $s.pronoun) }
        Hairline()
        SetupRow(label: "Slack 멤버 ID", help: "Slack 프로필 → ⋮ → 멤버 ID 복사") { SetupField(text: $s.slackId, placeholder: "U로 시작하는 ID", mono: true) }
      }
      group("지켜볼 곳", "봇이 읽고 답하는 곳") {
        SetupRow(label: "지켜볼 채널", help: "한 줄에 하나: 채널 링크나 C로 시작하는 ID. 비워 두면 나를 부르거나 DM할 때만 답해요", optional: true) {
          SetupLines(text: $s.channels, placeholder: "채널 링크 (…/archives/C…)")
        }
        Hairline()
        SetupRow(label: "코드 레포", help: "한 줄에 하나: GitHub 주소. 답할 때 코드를 읽어요", optional: true) {
          SetupLines(text: $s.repos, placeholder: "https://github.com/조직/레포")
        }
      }
      group("Claude", "답을 만드는 모델") {
        SetupRow(label: "Claude 토큰", help: "터미널에서 claude setup-token을 실행하고 나온 토큰을 붙여 넣어요. 이 맥의 .env에만 저장해요") {
          SetupField(text: $s.token, placeholder: "sk-ant-oat01-…", secure: true, mono: true)
        }
      }
      checks
      footer
    }
    .frame(maxWidth: 760, alignment: .leading)
    .padding(.horizontal, 32).padding(.vertical, 40)
    .frame(maxWidth: .infinity)
  }

  func group<C: View>(_ title: String, _ about: String, @ViewBuilder _ rows: () -> C) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Text(title).font(TS.title).foregroundStyle(p.fg)
        Text(about).font(TS.caption).foregroundStyle(p.mutedFg)
      }
      VStack(spacing: 0) { rows() }
        .background(p.surface, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(p.surfaceBorder, lineWidth: 1))
    }
  }

  var checks: some View {
    let token = s.token.isEmpty ? SetupCheck(ok: false, value: "아직 없음", detail: "위 Claude 토큰 칸에 붙여 넣어 주세요") : SetupCheck(ok: true, value: "입력함")
    return VStack(alignment: .leading, spacing: 8) {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Text("점검").font(TS.title).foregroundStyle(p.fg)
        Text("이 맥에서 봇이 돌 수 있는지").font(TS.caption).foregroundStyle(p.mutedFg)
        Spacer()
        TextButton(text: s.checking ? "점검 중…" : "다시 점검", icon: "arrow.clockwise") { s.runChecks() }.disabled(s.checking)
      }
      VStack(spacing: 0) {
        CheckRow(label: "Claude Code", check: s.claude, pending: s.checking)
        Hairline()
        CheckRow(label: "node", check: s.node, pending: s.checking)
        Hairline()
        CheckRow(label: "Claude 토큰", check: token, pending: false)
      }
      .background(p.surface, in: RoundedRectangle(cornerRadius: 8))
      .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(p.surfaceBorder, lineWidth: 1))
      Text("Slack은 claude.ai의 Slack 커넥터로 읽고 써요 · claude.ai 설정 → 커넥터에서 Slack을 연결해 두세요")
        .font(TS.caption).foregroundStyle(p.mutedFg).fixedSize(horizontal: false, vertical: true)
    }
  }

  var footer: some View {
    VStack(alignment: .leading, spacing: 10) {
      Hairline()
      HStack(alignment: .center, spacing: 12) {
        if let e = s.error {
          Image(systemName: "exclamationmark.circle").font(.system(size: 13)).foregroundStyle(p.destructive)
          Text(e).font(TS.body).foregroundStyle(p.destructive).fixedSize(horizontal: false, vertical: true)
        } else {
          Text(s.busy ?? "연습 모드로 시작해요 · 설정에서 언제든 바꿀 수 있어요").font(TS.caption).foregroundStyle(p.mutedFg)
        }
        Spacer(minLength: 12)
        PrimaryButton(text: s.busy == nil ? "시작" : "시작 중…", disabled: s.busy != nil) { s.start() }
      }
      Text("기록과 설정은 이 맥의 \(shortPath(AppPaths.dataRoot))에만 저장해요").font(TS.caption).foregroundStyle(p.faint)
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
          if optional { Text("선택").font(TS.caption).foregroundStyle(p.faint) }
        }
        Text(help).font(TS.caption).foregroundStyle(p.mutedFg).fixedSize(horizontal: false, vertical: true)
      }
      .frame(width: 260, alignment: .leading)
      Spacer(minLength: 0)
      control.frame(maxWidth: 400, alignment: .trailing)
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
    CodeEditor(text: $text, editable: true, inset: NSSize(width: 6, height: 6))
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

/// One 점검 line (the 상태 page's look): muted key, the value in ink; colour only when something needs doing.
struct CheckRow: View {
  @Environment(\.palette) var p
  let label: String
  let check: SetupCheck?
  let pending: Bool
  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 12) {
      Text(label).font(TS.label).foregroundStyle(p.mutedFg).frame(width: 110, alignment: .leading)
      VStack(alignment: .leading, spacing: 2) {
        if let c = check, !pending {
          HStack(spacing: 6) {
            Image(systemName: c.ok ? "checkmark.circle" : "exclamationmark.circle").font(.system(size: 12)).foregroundStyle(c.ok ? p.mutedFg : p.warning)
            Text(c.value).font(TS.label.monospacedDigit()).foregroundStyle(c.ok ? p.fg : p.warning).lineLimit(1).truncationMode(.middle)
          }
          if !c.detail.isEmpty {
            Text(c.detail).font(TS.caption).foregroundStyle(p.mutedFg).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
          }
        } else {
          Text(pending ? "확인 중…" : "—").font(TS.label).foregroundStyle(p.mutedFg)
        }
      }
      Spacer(minLength: 0)
    }
    .padding(.horizontal, 16).padding(.vertical, 10)
  }
}

/// The one filled button (시작): ink on the canvas colour.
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

/// A slim strip under the dashboard's page header: 연습 모드, a missing token, the login item.
struct Banner: View {
  @Environment(\.palette) var p
  let icon: String
  let text: String
  let button: String
  let action: () -> Void
  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: icon).font(.system(size: 12)).foregroundStyle(p.mutedFg)
      Text(text).font(TS.caption).foregroundStyle(p.fg).lineLimit(2)
      Spacer(minLength: 8)
      TextButton(text: button, action: action)
    }
    .padding(.horizontal, 24).padding(.vertical, 7)
    .background(p.muted.opacity(0.6))
  }
}

/// `SlackMe --setup-snapshot <out.png> [--appearance dark]`: the setup page for the current data root, after a real
/// 점검, drawn through an offscreen window that is never shown (so its text fields draw as they do live).
@MainActor
func setupSnapshot(_ out: String, dark: Bool) -> Bool {
  _ = NSApplication.shared
  NSApp.setActivationPolicy(.prohibited)
  let s = SetupModel()
  s.runChecks()
  let end = Date().addingTimeInterval(25)
  while s.checking && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
  let page = Themed { SetupPage(s: s, snapshot: true) }.environment(\.colorScheme, dark ? .dark : .light)
  // The page's own height at the dashboard's width; the hosting view must not resize the window to anything else.
  let fit = NSHostingController(rootView: page).sizeThatFits(in: NSSize(width: 1200, height: 10_000)).height
  let size = NSSize(width: 1200, height: min(max(ceil(fit), 600), 4000))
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
  let slack = ["slack", "com"].joined(separator: ".")
  let ws = "https://team0fake.\(slack)"
  let ch = SetupModel.parseChannels("\(ws)/archives/C0FAKECHAN1\n\nC0FAKECHAN2 개발팀\n\(ws)/archives/C0FAKECHAN1/p1700000000000100")
  check("setup: channel links and ids, deduped, workspace from the first link",
    ch.error == nil && ch.channels == [.init(id: "C0FAKECHAN1", name: "C0FAKECHAN1"), .init(id: "C0FAKECHAN2", name: "개발팀")] && ch.workspaceUrl == ws)
  check("setup: no channels is fine", SetupModel.parseChannels(" \n").channels.isEmpty && SetupModel.parseChannels("").error == nil)
  check("setup: a channel name alone is refused", SetupModel.parseChannels("general").error?.contains("1번째") == true)
  let client = SetupModel.parseChannels("https://app.\(slack)/client/T0FAKETEAM1/C0FAKECHAN3")
  check("setup: web client links give the id, not a workspace", client.channels.first?.id == "C0FAKECHAN3" && client.workspaceUrl == nil)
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
