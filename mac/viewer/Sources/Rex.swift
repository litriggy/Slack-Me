// 원격 Rex (Swift 봇): the owner's remote Rex hosts — answers may read a host's terminals, and a command may run on a
// host only after the owner's ✅ (always, the owner's own request included). The bot does the work (its built-in Rex MCP
// server, swift/Sources/SlackMePack/Rex*.swift); the app only edits the config's `rex.hosts` (risky: 실행).
//
//   시작하기   `onboard discover` also says "rex": {"available", "hosts": [labels]}; they show as an optional checklist,
//             everything off until ticked; 시작 adds the ticked ones to the init request (`rex: {"hosts": […]}`).
//   설정       원격 (Rex): the hosts with 읽기 / 실행은 승인 후 switches, 추가 by name or address, 불러오기 from
//             `onboard discover --no-slack --no-repos`, and rex's own path.
// Hooks elsewhere are one line each: SetupModel (rex, found, start), SetupPage (the list), the settings sections,
// FieldRow (the hosts control), Field.show (the confirm's words), the selftest.

import AppKit
import SwiftUI

// MARK: - The rules (pure, --selftest)

/// One host as the config keeps it (rex.hosts[i]).
struct RexHost: Equatable, Identifiable {
  var server: String
  var label: String
  /// What can be checked there ("" = not said): the answering model picks a host by it.
  var about = ""
  var read: Bool
  var run: Bool
  var id: String { label.lowercased() }

  /// The config's list as the bot reads it: a missing label is the server, read is on and run off unless said.
  static func list(_ v: Any?) -> [RexHost] {
    (v as? [Any] ?? []).compactMap { x in
      guard let o = x as? [String: Any], let server = o["server"] as? String else { return nil }
      return RexHost(
        server: server, label: o["label"] as? String ?? server, about: o["about"] as? String ?? "", read: o["read"] as? Bool ?? true,
        run: o["run"] as? Bool ?? false)
    }
  }

  /// What is saved: every field written out (the confirm and the raw JSON say exactly what each host may do); `about`
  /// as typed, left out while it is blank.
  static func json(_ hosts: [RexHost]) -> [[String: Any]] {
    hosts.map { h in
      var o: [String: Any] = ["server": h.server, "label": h.label, "read": h.read, "run": h.run]
      if !h.about.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { o["about"] = h.about }
      return o
    }
  }
}

/// One of the owner's hosts on the setup page: off until ticked.
struct RexSetupItem: Equatable, Identifiable {
  let label: String
  var read = false
  var run = false
  /// 여기서 확인할 수 있는 것, typed on the page.
  var about = ""
  var id: String { label.lowercased() }
}

enum RexRules {
  /// The one line every Rex screen says.
  static let explain = "읽기를 켠 호스트는 답할 때 터미널 내용을 참고해요 · 명령 실행은 항상 내 ✅ 승인 뒤에만 해요"
  /// The `about` field: its name, its one line of help, an example.
  static let aboutLabel = "여기서 확인할 수 있는 것"
  static let aboutHelp = "Claude가 어떤 질문에 이 호스트를 볼지 정할 때 써요"
  static let aboutPlaceholder = "예: 검증자 노드 로그, 인덱서 DB 상태, 배포 결과"

  /// What is typed for `about`, kept to what the bot's config takes (ConfigLoader.rexAbout): one line here, none of
  /// { } < > ` " \ (the prompt's and the config's), at most 300. Spaces are kept as typed (the bot trims).
  static func cleanAbout(_ typed: String) -> String {
    var out = ""
    var n = 0
    for ch in typed {
      let c: Character = ch.isNewline || ch == "\t" ? " " : ch
      if "{}<>`\"\\".contains(c) || c.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) { continue }
      n += c.utf16.count
      if n > 300 { break }
      out.append(c)
    }
    return out
  }

  /// A host label or server address the bot's config takes (ConfigLoader.rexServer).
  static func isServer(_ s: String) -> Bool {
    s.range(of: #"^[A-Za-z0-9_\[][A-Za-z0-9._~:/@\[\]%+-]{0,199}$"#, options: .regularExpression) != nil
  }

  /// onboard discover's "rex" (nil: the bot did not say — an older bot, or the reply failed): whether rex is on this
  /// Mac, its hosts' labels (only those the config takes, each once), why reading them failed.
  static func discovered(_ reply: [String: Any]) -> (available: Bool, hosts: [String], error: String?)? {
    guard reply["ok"] as? Bool == true, let r = reply["rex"] as? [String: Any] else { return nil }
    var hosts: [String] = []
    for case let h as String in r["hosts"] as? [Any] ?? [] {
      let t = h.trimmingCharacters(in: .whitespaces)
      if isServer(t) && !hosts.contains(where: { $0.lowercased() == t.lowercased() }) { hosts.append(t) }
    }
    let error = (r["error"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    return (r["available"] as? Bool ?? false, hosts, error)
  }

  /// Found hosts into the setup list: new ones off, the ones there keep their switches and place.
  static func merge(_ cur: [RexSetupItem], _ found: [String]) -> [RexSetupItem] {
    var out = cur
    for l in found where !out.contains(where: { $0.id == l.lowercased() }) { out.append(RexSetupItem(label: l)) }
    return out
  }

  /// 시작's init request with the hosts ticked (read or run on) as `rex: {"hosts": […]}`; exactly `op` when none is.
  static func initOp(_ op: [String: Any], _ items: [RexSetupItem]) -> [String: Any] {
    let on = items.filter { $0.read || $0.run }
    guard !on.isEmpty else { return op }
    var out = op
    out["rex"] = ["hosts": RexHost.json(on.map {
      RexHost(server: $0.label, label: $0.label, about: cleanAbout($0.about).trimmingCharacters(in: .whitespaces), read: $0.read, run: $0.run)
    })]
    return out
  }

  /// A typed host added to the list (read on, run off): trimmed, one the config takes, not listed yet (ignoring case).
  static func add(_ typed: String, to hosts: [RexHost]) -> (hosts: [RexHost], error: String?) {
    let t = typed.trimmingCharacters(in: .whitespacesAndNewlines)
    if t.isEmpty { return (hosts, nil) }
    guard isServer(t) else { return (hosts, "호스트 이름이나 주소로 보이지 않아요 · rex hosts의 이름이나 ssh://… 주소를 넣어 주세요") }
    if hosts.contains(where: { $0.id == t.lowercased() || $0.server.lowercased() == t.lowercased() }) { return (hosts, "이미 있는 호스트예요") }
    if hosts.count >= 20 { return (hosts, "호스트는 20개까지예요") }
    return (hosts + [RexHost(server: t, label: t, read: true, run: false)], nil)
  }

  /// What the confirm shows for rex.hosts: "devbox(읽기·실행 — 검증자 노드 로그…), studio(읽기)", "없음".
  static func summary(_ v: Any?) -> String {
    let hosts = RexHost.list(v)
    if hosts.isEmpty { return "없음" }
    return hosts.map { h in
      let what = [h.read ? "읽기" : nil, h.run ? "실행" : nil].compactMap { $0 }
      let about = h.about.trimmingCharacters(in: .whitespacesAndNewlines)
      let note = about.isEmpty ? "" : " — " + (about.count > 20 ? String(about.prefix(20)) + "…" : about)
      return "\(h.label)(\(what.isEmpty ? "꺼짐" : what.joined(separator: "·"))\(note))"
    }.joined(separator: ", ")
  }
}

// MARK: - 시작하기

@MainActor
final class RexSetupModel: ObservableObject {
  @Published var items: [RexSetupItem] = []

  /// onboard discover's reply: the owner's hosts into the list (all off).
  func found(_ reply: [String: Any]) {
    guard let d = RexRules.discovered(reply) else { return }
    items = RexRules.merge(items, d.hosts)
  }

  func set(_ id: String, read: Bool? = nil, run: Bool? = nil, about: String? = nil) {
    guard let i = items.firstIndex(where: { $0.id == id }) else { return }
    if let read { items[i].read = read }
    if let run { items[i].run = run }
    if let about { items[i].about = RexRules.cleanAbout(about) }
  }

  /// 시작's init request with the ticked hosts.
  func adding(to op: [String: Any]) -> [String: Any] { RexRules.initOp(op, items) }
}

/// The optional "원격 Rex" checklist under 코드 레포 (only when discover found hosts), in 시작하기's group look.
struct RexSetupList: View {
  @Environment(\.palette) var p
  @ObservedObject var r: RexSetupModel
  var body: some View {
    if !r.items.isEmpty {
      SetupGroup(title: "원격 Rex", about: "선택 · 다른 컴퓨터의 Rex 터미널 · 처음엔 모두 꺼져 있어요") {
        ForEach(r.items) { item in
          RexHostRow(
            label: item.label, detail: nil, read: item.read, run: item.run, setRead: { r.set(item.id, read: $0) }, setRun: { r.set(item.id, run: $0) })
          if item.read || item.run {
            RexAboutField(text: Binding(get: { r.items.first { $0.id == item.id }?.about ?? "" }, set: { r.set(item.id, about: $0) }))
              .padding(.horizontal, 16).padding(.bottom, 10)
          }
          Hairline()
        }
        VStack(alignment: .leading, spacing: 4) {
          Text(RexRules.explain)
          if r.items.contains(where: { $0.read || $0.run }) { Text("\(RexRules.aboutLabel): \(RexRules.aboutHelp)") }
        }
        .font(TS.caption).foregroundStyle(p.mutedFg).fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.vertical, 10)
      }
    }
  }
}

/// 여기서 확인할 수 있는 것, under a host: what is typed is kept to what the config takes (RexRules.cleanAbout).
struct RexAboutField: View {
  @Environment(\.palette) var p
  @Binding var text: String
  var body: some View {
    HStack(spacing: 8) {
      Text(RexRules.aboutLabel).font(TS.caption).foregroundStyle(p.mutedFg).fixedSize()
      SetupField(text: $text, placeholder: RexRules.aboutPlaceholder)
    }
    .help(RexRules.aboutHelp)
  }
}

/// One host: its name (and address), 읽기 and 실행은 승인 후, and 삭제 where it can be removed.
struct RexHostRow: View {
  @Environment(\.palette) var p
  let label: String
  let detail: String?
  let read: Bool
  let run: Bool
  let setRead: (Bool) -> Void
  let setRun: (Bool) -> Void
  var remove: (() -> Void)? = nil
  var body: some View {
    HStack(alignment: .center, spacing: 10) {
      VStack(alignment: .leading, spacing: 2) {
        Text(label).font(TS.label).foregroundStyle(p.fg).lineLimit(1).truncationMode(.middle)
        if let detail { Text(detail).font(TS.caption).foregroundStyle(p.mutedFg).lineLimit(1).truncationMode(.middle) }
      }
      Spacer(minLength: 8)
      RexCheck(text: "읽기", on: read, set: setRead).help("답할 때 이 호스트의 세션과 터미널 내용을 읽어요")
      RexCheck(text: "실행은 승인 후", on: run, set: setRun).help("명령을 제안하면 내가 ✅로 승인한 뒤에만 이 호스트에서 실행돼요")
      if let remove { IconButton(icon: "trash", help: "이 호스트 빼기", action: remove) }
    }
    .padding(.horizontal, 16).padding(.vertical, 9)
  }
}

/// A tick box with its word (drawn: system toggles do not draw offscreen).
struct RexCheck: View {
  @Environment(\.palette) var p
  let text: String
  let on: Bool
  let set: (Bool) -> Void
  var body: some View {
    Button { set(!on) } label: {
      HStack(spacing: 5) {
        Image(systemName: on ? "checkmark.square.fill" : "square").font(.system(size: 13)).foregroundStyle(on ? p.brand : p.mutedFg)
        Text(text).font(TS.caption).foregroundStyle(p.fg)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(PressStyle())
  }
}

// MARK: - 설정 › 원격 (Rex)

let rexSettingsSection = SettingsSection(
  id: "rex", title: "원격 (Rex)", icon: "server.rack",
  about: "다른 컴퓨터의 Rex 터미널: 읽기를 켜면 답할 때 그 내용을 참고하고, 명령 실행은 항상 내 ✅ 승인 뒤에만 해요 (Swift 봇)", fields: [
    Field(
      path: ["rex", "hosts"], label: "원격 호스트", kind: .list, help: "rex hosts의 이름이나 서버 주소 · 읽기는 답변에 쓰이고, 실행은 항상 ✅ 승인 뒤에만 해요",
      risk: .runsCode, fallback: [Any]()),
    Field(path: ["rex", "bin"], label: "rex 실행 파일", kind: .text, help: "비워 두면 PATH와 Rex 앱 안에서 찾아요", risk: .runsCode, optional: true),
  ])

/// 원격 호스트: the hosts with their switches, 추가, Rex에서 불러오기. Every change is an edit of rex.hosts, saved (with the
/// risky confirm) like any other field.
struct RexHostsControl: View {
  @Environment(\.palette) var p
  @ObservedObject var s: SettingsModel
  let f: Field
  @State private var draft = ""
  @State private var note: (String, Level)?
  @State private var found: [String] = []
  @State private var loading = false

  var hosts: [RexHost] { RexHost.list(s.value(f)) }

  func update(_ h: [RexHost]) { s.set(f, RexHost.json(h)) }

  func change(_ id: String, _ edit: (inout RexHost) -> Void) {
    var h = hosts
    guard let i = h.firstIndex(where: { $0.id == id }) else { return }
    edit(&h[i])
    update(h)
  }

  var body: some View {
    VStack(alignment: .trailing, spacing: 8) {
      if AppPaths.engine != .swift {
        Text("Swift 봇에서 쓸 수 있어요 (config/bot-launch.json engine)").font(TS.caption).foregroundStyle(p.mutedFg).multilineTextAlignment(.trailing)
      }
      VStack(spacing: 0) {
        if hosts.isEmpty {
          Text("아직 없어요").font(TS.caption).foregroundStyle(p.mutedFg).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.vertical, 9)
        }
        ForEach(Array(hosts.enumerated()), id: \.element.id) { i, h in
          if i > 0 { Hairline() }
          RexHostRow(
            label: h.label, detail: h.server == h.label ? nil : h.server, read: h.read, run: h.run, setRead: { v in change(h.id) { $0.read = v } },
            setRun: { v in change(h.id) { $0.run = v } }, remove: { update(hosts.filter { $0.id != h.id }) }
          )
          .padding(.horizontal, -6)
          RexAboutField(text: Binding(get: { hosts.first { $0.id == h.id }?.about ?? "" }, set: { v in change(h.id) { $0.about = RexRules.cleanAbout(v) } }))
            .padding(.horizontal, 10).padding(.bottom, 9)
        }
      }
      .background(p.canvas, in: RoundedRectangle(cornerRadius: 6))
      .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(p.surfaceBorder, lineWidth: 1))
      if !hosts.isEmpty {
        Text("\(RexRules.aboutLabel): \(RexRules.aboutHelp)").font(TS.caption).foregroundStyle(p.mutedFg).multilineTextAlignment(.trailing)
      }
      HStack(spacing: 8) {
        SetupField(text: $draft, placeholder: "호스트 이름 또는 ssh://… 주소", mono: true).onSubmit(addTyped)
        TextButton(text: "추가", icon: "plus") { addTyped() }.disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
      }
      HStack(spacing: 8) {
        if loading { Spinner() }
        TextButton(text: loading ? "불러오는 중…" : "Rex에서 불러오기", icon: "arrow.down.circle") { load() }.disabled(loading)
          .help("이 맥의 rex hosts 목록에서 이름을 가져와요 · 고른 것만 추가돼요")
      }
      ForEach(found.filter { l in !hosts.contains { $0.id == l.lowercased() } }, id: \.self) { l in
        TextButton(text: "\(l) 추가", icon: "plus.circle") {
          let r = RexRules.add(l, to: hosts)
          if let e = r.error { note = (e, .warn) } else { update(r.hosts) }
        }
      }
      if let n = note {
        Text(n.0).font(TS.caption).foregroundStyle(p.attention(n.1) ?? p.mutedFg).multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  func addTyped() {
    let r = RexRules.add(draft, to: hosts)
    if let e = r.error { return note = (e, .warn) }
    note = nil
    draft = ""
    update(r.hosts)
  }

  /// `onboard discover --no-slack --no-repos`: only the Rex part (local, quick).
  func load() {
    guard var cmd = AppPaths.onboardCommand("discover") else { return note = ("이 봇에서는 불러올 수 없어요 · 이름을 직접 넣어 주세요", .warn) }
    cmd.argv += ["--no-slack", "--no-repos"]
    loading = true
    note = nil
    OnboardRun.start(.discover, command: cmd) { reply in
      loading = false
      guard let d = RexRules.discovered(reply) else { return note = ((reply["error"] as? String) ?? "불러오지 못했어요", .bad) }
      if !d.available { return note = ("이 맥에서 rex를 찾지 못했어요 · 이름을 직접 넣어 주세요", .warn) }
      if let e = d.error { return note = (e, .warn) }
      found = d.hosts
      if d.hosts.allSatisfy({ l in hosts.contains { $0.id == l.lowercased() } }) { note = ("새로 추가할 호스트가 없어요", .neutral) }
    }
  }
}

#if SLACKME_SELFTEST
// MARK: - Selftest

/// The rules above (`--selftest`). Invented hosts only.
func rexSelftest(_ check: (String, Bool) -> Void) {
  let reply: [String: Any] = [
    "ok": true, "profile": NSNull(), "channels": [Any](), "repos": [Any](),
    "rex": ["available": true, "hosts": ["devbox", " studio ", "DEVBOX", "has space", "-x", 3], "error": ""],
  ]
  let d = RexRules.discovered(reply)
  check("rex discover: labels the config takes, each once, trimmed; no error when empty", d?.available == true && d?.hosts == ["devbox", "studio"] && d?.error == nil)
  check("rex discover: an older bot (no rex key) or a failed reply says nothing",
    RexRules.discovered(["ok": true]) == nil && RexRules.discovered(["ok": false, "rex": ["hosts": ["a"]]]) == nil)
  check("rex discover: rex missing, or failing with its reason",
    RexRules.discovered(["ok": true, "rex": ["available": false, "hosts": [Any]()]])?.available == false
      && RexRules.discovered(["ok": true, "rex": ["available": true, "hosts": [Any](), "error": "읽지 못했어요"]])?.error == "읽지 못했어요")
  check("rex servers: labels and addresses rex -S takes, never a leading '-' or shell characters",
    ["devbox", "ssh://fake@h:2222", "[::1]:7000", "h_1.example"].allSatisfy(RexRules.isServer)
      && !["-S", "dev box", "a;b", "", "/tmp/sock", "x{y}"].contains(where: RexRules.isServer))

  var items = RexRules.merge([], ["devbox", "studio"])
  check("setup: found hosts listed, all off", items.map(\.label) == ["devbox", "studio"] && items.allSatisfy { !$0.read && !$0.run })
  let base: [String: Any] = ["kind": "init", "slackUserId": "U0FAKEUSER1"]
  check("setup: nothing ticked → exactly the request as before", canonical(RexRules.initOp(base, items)) == canonical(base))
  items[1].read = true
  items[1].run = true
  items = RexRules.merge(items, ["STUDIO", "lab"])
  check("setup: a second discover keeps the switches, adds new hosts off", items.map(\.label) == ["devbox", "studio", "lab"] && items[1].run && !items[2].read)
  items[0].read = true
  let op = RexRules.initOp(base, items)
  check("setup: the ticked hosts go into init as rex.hosts (server = the label), the rest of the request unchanged",
    canonical(op["rex"]) == canonical(["hosts": [
      ["server": "devbox", "label": "devbox", "read": true, "run": false], ["server": "studio", "label": "studio", "read": true, "run": true],
    ]]) && op["kind"] as? String == "init" && op["slackUserId"] as? String == "U0FAKEUSER1")

  let saved = RexHost.list([["server": "devbox"], ["server": "ssh://fake@h", "label": "studio", "read": false, "run": true], "junk", ["label": "no server"]])
  check("settings: the config's hosts as the bot reads them (label = server, read on, run off by default)",
    saved == [RexHost(server: "devbox", label: "devbox", read: true, run: false), RexHost(server: "ssh://fake@h", label: "studio", read: false, run: true)])
  check("settings: what the confirm shows", RexRules.summary(RexHost.json(saved)) == "devbox(읽기), studio(실행)" && RexRules.summary(nil) == "없음"
    && RexRules.summary([["server": "x", "read": false]]) == "x(꺼짐)")
  let added = RexRules.add("  lab  ", to: saved)
  check("settings: a typed host is added with read on, run off", added.error == nil && added.hosts.last == RexHost(server: "lab", label: "lab", read: true, run: false))
  check("settings: a duplicate (by label or server, ignoring case), a bad name or the 21st host is refused",
    RexRules.add("DEVBOX", to: saved).error != nil && RexRules.add("SSH://FAKE@H", to: saved).error != nil && RexRules.add("a b", to: saved).error != nil
      && RexRules.add("h21", to: (1...20).map { RexHost(server: "h\($0)", label: "h\($0)", read: true, run: false) }).error != nil
      && RexRules.add("  ", to: saved).hosts == saved)
  // 여기서 확인할 수 있는 것 (rex.hosts[].about).
  check("about: kept to what the config takes — no { } < > ` \" \\ or control characters, one line, at most 300; spaces as typed",
    RexRules.cleanAbout("검증자 {로그} <a> `b` \"c\" d\\e\n둘째 줄\t끝 ") == "검증자 로그 a b c de 둘째 줄 끝 "
      && RexRules.cleanAbout(String(repeating: "가", count: 400)).count == 300)
  var withAbout = RexRules.merge([], ["devbox", "studio"])
  withAbout[0].read = true
  withAbout[0].about = "  검증자 노드 로그, 인덱서 DB 상태 "
  withAbout[1].about = "not ticked"
  check("setup: a ticked host's about goes into init, trimmed; a blank one or an unticked host's does not",
    canonical(RexRules.initOp(base, withAbout)["rex"]) == canonical(["hosts": [["server": "devbox", "label": "devbox", "about": "검증자 노드 로그, 인덱서 DB 상태", "read": true, "run": false]]])
      && canonical(RexRules.initOp(base, [RexSetupItem(label: "lab", read: true, about: "   ")])["rex"]) == canonical(["hosts": [["server": "lab", "label": "lab", "read": true, "run": false]]]))
  let described = RexHost.list([["server": "devbox", "about": "검증자 노드 로그"], ["server": "studio", "about": 3]])
  check("settings: about read from the config (absent or not text: none) and saved as typed, left out while blank",
    described.map(\.about) == ["검증자 노드 로그", ""]
      && canonical(RexHost.json(described)) == canonical([
        ["server": "devbox", "label": "devbox", "about": "검증자 노드 로그", "read": true, "run": false], ["server": "studio", "label": "studio", "read": true, "run": false],
      ])
      && RexHost.json([RexHost(server: "x", label: "x", about: "  ", read: true, run: false)]).first?["about"] == nil)
  check("settings: the confirm names a host's about, cut short",
    RexRules.summary(RexHost.json(described)) == "devbox(읽기 — 검증자 노드 로그), studio(읽기)"
      && RexRules.summary([["server": "x", "about": String(repeating: "가", count: 30)]]) == "x(읽기 — \(String(repeating: "가", count: 20))…)")
  check("settings: the section edits rex.hosts and rex.bin, both risky (실행)",
    rexSettingsSection.fields.map(\.id) == ["rex.hosts", "rex.bin"] && rexSettingsSection.fields.allSatisfy { $0.risk == .runsCode }
      && rexSettingsSection.about.contains("✅"))
}
#endif
