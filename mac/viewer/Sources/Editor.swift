// 문서: the bot's rules and knowledge as plain-text files, edited in place. The app READS files itself but never writes
// one: every save goes through the bot's own save tool (BotScript: scripts/app-save.ts, or slackme-save for the Swift
// bot — the same protocol), which checks that the file did not change
// since it was opened, refuses read-only files, blocks private terms and secrets in what the answering model can read,
// backs up the previous version to state/edits/ and writes atomically.

import AppKit
import CryptoKit
import SwiftUI

// MARK: - The bot's save script

enum BotScript {
  /// Runs the bot's save tool in the code root with the bot's environment (AppPaths.saveCommand: `node --import tsx
  /// scripts/app-save.ts`, or slackme-save beside slackme-bot), sends `request` on stdin and hands back its one-line JSON
  /// reply on the main thread.
  static func run(_ request: [String: Any], _ done: @escaping @MainActor ([String: Any]) -> Void) {
    func fail(_ why: String) { DispatchQueue.main.async { MainActor.assumeIsolated { done(["ok": false, "error": why]) } } }
    guard let c = AppPaths.saveCommand() else {
      return fail(SwiftBot.missing(engine: AppPaths.engine, mode: AppPaths.mode, codeRoot: AppPaths.codeRoot, save: true))
    }
    guard let body = try? JSONSerialization.data(withJSONObject: request) else { return fail("요청을 만들지 못했어요") }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: c.argv[0])
    p.arguments = Array(c.argv.dropFirst())
    p.currentDirectoryURL = URL(fileURLWithPath: c.cwd)
    p.environment = c.env
    let input = Pipe(), output = Pipe(), errors = Pipe()
    p.standardInput = input
    p.standardOutput = output
    p.standardError = errors
    // Collect as it arrives: a full pipe would block the script before it exits.
    final class Buffer: @unchecked Sendable {
      var out = Data(), err = Data()
      let lock = NSLock()
    }
    let buf = Buffer()
    output.fileHandleForReading.readabilityHandler = { h in
      let d = h.availableData
      buf.lock.lock(); buf.out.append(d); buf.lock.unlock()
    }
    errors.fileHandleForReading.readabilityHandler = { h in
      let d = h.availableData
      buf.lock.lock(); buf.err.append(d); buf.lock.unlock()
    }
    p.terminationHandler = { proc in
      output.fileHandleForReading.readabilityHandler = nil
      errors.fileHandleForReading.readabilityHandler = nil
      buf.lock.lock()
      buf.out.append(output.fileHandleForReading.readDataToEndOfFile())
      buf.err.append(errors.fileHandleForReading.readDataToEndOfFile())
      let out = buf.out, err = buf.err
      buf.lock.unlock()
      let line = String(decoding: out, as: UTF8.self).split(separator: "\n").last.map(String.init) ?? ""
      let reply = (line.data(using: .utf8)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
      let status = proc.terminationStatus
      let tail = String(decoding: err, as: UTF8.self).split(separator: "\n").suffix(3).joined(separator: " · ")
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          done(reply ?? ["ok": false, "error": "저장 스크립트가 답하지 않았어요 (종료 코드 \(status)) \(tail)"])
        }
      }
    }
    do { try p.run() } catch { return fail("저장 스크립트를 실행하지 못했어요: \(error.localizedDescription)") }
    // Off the main thread: a body bigger than the pipe buffer would block until node reads it.
    let stdin = input.fileHandleForWriting
    DispatchQueue.global(qos: .userInitiated).async {
      stdin.write(body)
      try? stdin.close()
    }
  }
}

func sha256Hex(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

// MARK: - The files

/// Which files the editor offers, and what it may do with each. The bot-side script holds the same list (by key) and
/// refuses anything else, so a file can only be written if BOTH sides agree.
struct DocFile: Identifiable, Equatable {
  enum Access: Equatable {
    case edit
    /// Editable, but the bot writes it too.
    case shared(String)
    case readOnly(String)
  }
  let id: String
  let title: String
  let path: String
  let group: String
  let access: Access
  /// When an edit takes effect.
  let applies: String
  /// The name scripts/app-save.ts knows the file by (nil: read-only here; the config goes through kind "config").
  var saveKey: String? = nil
  var json: Bool { path.hasSuffix(".json") }

  /// This install's files: the data root's, plus the profile files config knowledge.ownerProfileFiles names.
  /// configURL: SLACKME_TEST_CONFIG points fixtures and snapshots at another file.
  static var all: [DocFile] {
    let profile = (AppConfig.value(["knowledge", "ownerProfileFiles"]) as? [Any])?.compactMap { $0 as? String }
    return list(
      data: AppPaths.dataRoot, profileFiles: profile, home: AppPaths.home, config: configURL.path,
      sessionsAudience: AppConfig.string(["sessionMemory", "audience"]))
  }

  /// Pure (--selftest pins it). app-save.ts finds a profile file by its NAME in ownerProfileFiles, so each name is listed
  /// once; owner-preferences.md is always 내 선호, and the first other one is the style-and-decisions source.
  /// `sessionsAudience` "owner": the session records stay in the state folder (app-only), else knowledge/ (plan §11.F).
  /// WIRE(wave2): the owner-only path is agent D's (state/session-memory/owner-sessions.md assumed here).
  static func list(data: String, profileFiles: [String]?, home: String, config: String, sessionsAudience: String? = nil) -> [DocFile] {
    func expand(_ p: String) -> String { p == "~" ? home : p.hasPrefix("~/") ? home + p.dropFirst() : p }
    func name(_ p: String) -> String { (p as NSString).lastPathComponent }
    let profile = (profileFiles ?? []).map(expand)
    let synced = "봇이 15분 안에 답변 자료로 옮기면 반영"
    let prefs = profile.first { name($0) == "owner-preferences.md" } ?? data + "/profile/owner-preferences.md"
    var seen: Set<String> = ["owner-preferences.md"]
    let others = profile.filter { seen.insert(name($0)).inserted }.enumerated().map { i, p in
      i == 0
        ? DocFile(id: "style", title: "말투·결정 원본", path: p, group: "내 정보", access: .edit, applies: synced, saveKey: "profile:\(name(p))")
        : DocFile(id: "profile:\(name(p))", title: "프로필 · \(name(p))", path: p, group: "내 정보", access: .edit, applies: synced, saveKey: "profile:\(name(p))")
    }
    let k = data + "/workspace/knowledge"
    return [
      DocFile(id: "rules", title: "답변 규칙", path: data + "/workspace/AGENTS.md", group: "규칙", access: .edit, applies: "다음 답변부터 반영", saveKey: "agents"),
      DocFile(id: "preferences", title: "내 선호", path: prefs, group: "내 정보", access: .edit, applies: synced, saveKey: "profile:owner-preferences.md"),
    ] + others + [
      DocFile(
        id: "decisions", title: "팀 결정", path: k + "/decisions.md", group: "봇이 쓰는 문서",
        access: .shared("봇이 채널 결정을 정리할 때 파일을 다시 써요 · 정리 중에는 저장을 막아요"), applies: "다음 답변부터 반영", saveKey: "decisions"),
      DocFile(
        id: "chat-decisions", title: "대화에서 나온 결정", path: k + "/owner-chat-decisions.md", group: "봇이 쓰는 문서",
        access: .shared("봇이 내 Claude 대화에서 찾은 결정을 30분마다 뒤에 덧붙여요"), applies: "다음 답변부터 반영", saveKey: "chat-decisions"),
      DocFile(id: "voice", title: "말투 요약", path: k + "/owner-voice.md", group: "봇이 쓰는 문서", access: .readOnly("봇이 기억을 정리할 때마다 새로 만들어요"), applies: ""),
      DocFile(id: "learned", title: "배운 것", path: k + "/owner-learned.md", group: "봇이 쓰는 문서", access: .readOnly("봇이 기억을 정리할 때마다 새로 만들어요"), applies: ""),
      DocFile(id: "reviews", title: "리뷰 기록", path: k + "/reviews.md", group: "봇이 쓰는 문서", access: .readOnly("리뷰가 끝날 때마다 봇이 새로 만들어요"), applies: ""),
      DocFile(
        id: "sessions", title: "작업 기록",
        path: sessionsAudience == "owner" ? data + "/state/session-memory/owner-sessions.md" : k + "/owner-sessions.md", group: "봇이 쓰는 문서",
        access: .readOnly("봇이 내 작업 세션을 정리할 때마다 새로 만들어요 (설정 › 작업 기록)"), applies: ""),
      DocFile(id: "config", title: "설정 원본 (JSON)", path: config, group: "설정", access: .edit, applies: "채널 설정 등 일부는 바로, 나머지는 봇이 쉴 때 다시 시작하며 반영"),
    ]
  }
  static func find(_ id: String) -> DocFile { all.first { $0.id == id } ?? all[0] }
}

// MARK: - Model

@MainActor
final class DocsModel: ObservableObject {
  /// What the page shows: the open file in the editor, or 자료 (imported documents, Imports.swift).
  enum Pane { case file, imports }
  @Published private(set) var pane = Pane.file
  @Published private(set) var file = DocFile.all[0]
  /// The editor buffer, and the file as it was when opened (dirty = they differ).
  @Published var text = ""
  @Published private(set) var loaded = ""
  @Published private(set) var sha = ""
  @Published private(set) var missing = false
  @Published private(set) var saving = false
  /// The last save's outcome, shown in the header ("저장됨 02:10", a refusal reason).
  @Published private(set) var note: (String, Level)?
  /// Called after a config save went through (the settings model reloads, the supervisor restarts the bot when idle).
  var onConfigSaved: (() -> Void)?
  /// Settings-page risk check for raw JSON saves.
  var confirmConfig: ((_ old: String, _ new: String) -> ConfirmResult)?

  var dirty: Bool { text != loaded }
  /// A doc the save script knows can be written even before it exists (saving creates it).
  var editable: Bool { if case .readOnly = file.access { return false } else { return !missing || file.saveKey != nil } }

  init() { load(DocFile.all[0]) }

  /// Opens another file; unsaved changes are asked about first.
  func open(_ id: String) {
    if pane == .imports && id == file.id { return pane = .file }
    guard id != file.id else { return }
    if dirty && !confirmDiscard() { return }
    pane = .file
    load(DocFile.find(id))
  }

  /// 자료: unsaved changes are asked about first, as when opening another file.
  func openImports() {
    guard pane != .imports else { return }
    if dirty && !confirmDiscard() { return }
    text = loaded
    pane = .imports
  }

  func reload() {
    if dirty && !confirmDiscard() { return }
    load(file)
  }

  func revert() { text = loaded }

  private func load(_ f: DocFile) {
    file = f
    note = nil
    if let data = FileManager.default.contents(atPath: f.path) {
      missing = false
      loaded = String(decoding: data, as: UTF8.self)
      sha = sha256Hex(data)
    } else {
      missing = true
      loaded = ""
      sha = sha256Hex(Data())  // app-save.ts reads a missing file as empty
    }
    text = loaded
  }

  func save() {
    guard pane == .file, dirty, editable, !saving else { return }
    // Frozen here: the text sent is what counts as saved, whatever is typed while node runs.
    let f = file, sent = text, base = sha
    if f.json {
      guard let new = try? JSONSerialization.jsonObject(with: Data(sent.utf8)) else {
        note = ("JSON 형식이 맞지 않아요", .bad)
        return
      }
      var confirmed: [String] = []
      if let check = confirmConfig {
        switch check(loaded, sent) {
        case .cancel: return
        case .proceed(let ids): confirmed = ids
        }
      }
      saving = true
      let old = try? JSONSerialization.jsonObject(with: Data(loaded.utf8))
      sendConfig(["kind": "config", "mode": "replace", "baseSha": base, "text": sent], confirmed: confirmed, old: old, new: new) { [weak self] reply in
        self?.finish(reply, f, sent)
      }
    } else {
      guard let key = f.saveKey else { return }
      // The digest reads decisions.md, works for minutes, then rewrites it: a save in between would be lost.
      if key == "decisions", Files.loadHealth()?.busy?.phase == "digest" {
        note = ("봇이 팀 결정을 정리하는 중이에요 · 끝난 뒤 저장해 주세요", .warn)
        return
      }
      saving = true
      BotScript.run(["kind": "doc", "file": key, "baseSha": base, "text": sent]) { [weak self] reply in self?.finish(reply, f, sent) }
    }
  }

  private func finish(_ reply: [String: Any], _ f: DocFile, _ sent: String) {
    saving = false
    let ok = reply["ok"] as? Bool == true
    if ok && f.json { onConfigSaved?() }  // even if another file is open now: reload settings, restart when idle
    guard file == f else { return }
    if ok {
      loaded = sent  // still dirty if more was typed meanwhile
      sha = reply["sha"] as? String ?? sha256Hex(Data(sent.utf8))
      let warnings = (reply["warnings"] as? [String]) ?? []
      note = (warnings.isEmpty ? "저장됨 \(timeFmt.string(from: Date()))" : warnings.joined(separator: " · "), warnings.isEmpty ? .ok : .warn)
      return
    }
    if reply["conflict"] as? Bool == true { return resolveConflict(f) }
    if reply["cancelled"] as? Bool == true {
      note = ("저장 안 함", .warn)
      return
    }
    note = ((reply["error"] as? String) ?? "저장하지 못했어요", .bad)
  }

  /// The file changed on disk since it was opened (usually the bot). Never overwrite it silently.
  private func resolveConflict(_ f: DocFile) {
    let disk = FileManager.default.contents(atPath: f.path).map { String(decoding: $0, as: UTF8.self) } ?? ""
    let appended = disk.hasPrefix(loaded) && disk.count > loaded.count ? String(disk.dropFirst(loaded.count)) : nil
    let a = NSAlert()
    a.messageText = "열어 둔 뒤에 파일이 바뀌었어요"
    a.informativeText =
      appended != nil
      ? "봇이 끝에 내용을 덧붙였어요. 합치면 내 수정에 봇이 덧붙인 내용을 이어 붙여 저장해요."
      : "봇이나 다른 편집기가 고친 것 같아요. 내 내용으로 덮어쓰면 그 변경은 사라져요(이전 버전은 state/edits/에 남아요)."
    if appended != nil { a.addButton(withTitle: "합쳐서 저장") }
    a.addButton(withTitle: "내 내용으로 덮어쓰기")
    a.addButton(withTitle: "다시 불러오기")
    a.addButton(withTitle: "취소")
    let r = a.runModal()
    // Re-read after the dialog: if the bot wrote again while it was open, what was shown is stale — start over.
    let now = FileManager.default.contents(atPath: f.path) ?? Data()
    guard String(decoding: now, as: UTF8.self) == disk else {
      note = ("파일이 또 바뀌었어요 · 다시 저장해 주세요", .warn)
      return
    }
    let base = sha256Hex(now)
    switch (appended != nil, r) {
    case (true, .alertFirstButtonReturn):
      text += appended!
      sha = base
      loaded = disk
      save()
    case (true, .alertSecondButtonReturn), (false, .alertFirstButtonReturn):
      sha = base
      loaded = disk
      save()
    case (true, .alertThirdButtonReturn), (false, .alertSecondButtonReturn):
      load(f)
    default:
      note = ("저장 안 함 · 파일이 바뀌었어요", .warn)
    }
  }

  private func confirmDiscard() -> Bool {
    let a = NSAlert()
    a.messageText = "저장하지 않은 수정이 있어요"
    a.informativeText = "\(file.title)의 수정 내용을 버릴까요?"
    a.addButton(withTitle: "버리기")
    a.addButton(withTitle: "취소")
    return a.runModal() == .alertFirstButtonReturn
  }
}

// MARK: - Views

/// NSTextView in plain-text mode: monospaced, no smart quotes/dashes/replacements (they would corrupt JSON and markdown),
/// undo, find bar (⌘F). The buffer is pushed back on every edit; an outside change (open, reload) replaces it.
struct CodeEditor: NSViewRepresentable {
  @Binding var text: String
  var editable: Bool
  var textColor: NSColor = .labelColor
  /// Space around the text: roomy on the 문서 page, tight in form fields.
  var inset = NSSize(width: 20, height: 16)

  func makeCoordinator() -> Coordinator { Coordinator(self) }

  func makeNSView(context: Context) -> NSScrollView {
    let scroll = NSTextView.scrollableTextView()
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = true
    guard let tv = scroll.documentView as? NSTextView else { return scroll }
    tv.delegate = context.coordinator
    tv.isRichText = false
    tv.importsGraphics = false
    tv.allowsUndo = true
    tv.usesFindBar = true
    tv.isIncrementalSearchingEnabled = true
    tv.isAutomaticQuoteSubstitutionEnabled = false
    tv.isAutomaticDashSubstitutionEnabled = false
    tv.isAutomaticTextReplacementEnabled = false
    tv.isAutomaticSpellingCorrectionEnabled = false
    tv.isContinuousSpellCheckingEnabled = false
    tv.isGrammarCheckingEnabled = false
    tv.isAutomaticLinkDetectionEnabled = false
    tv.isAutomaticDataDetectionEnabled = false
    tv.smartInsertDeleteEnabled = false
    tv.drawsBackground = false
    tv.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
    tv.textColor = textColor
    tv.textContainerInset = inset
    tv.string = text
    tv.isEditable = editable
    return scroll
  }

  func updateNSView(_ scroll: NSScrollView, context: Context) {
    context.coordinator.parent = self
    guard let tv = scroll.documentView as? NSTextView else { return }
    tv.isEditable = editable
    tv.textColor = textColor
    if tv.string != text {  // opened another file, reloaded or reverted: not an edit, so no undo step
      tv.string = text
      tv.undoManager?.removeAllActions()
      tv.scrollToBeginningOfDocument(nil)
    }
  }

  final class Coordinator: NSObject, NSTextViewDelegate {
    var parent: CodeEditor
    init(_ parent: CodeEditor) { self.parent = parent }
    func textDidChange(_ n: Notification) {
      guard let tv = n.object as? NSTextView else { return }
      parent.text = tv.string
    }
  }
}

/// The page: a notice line for shared / read-only / missing files, then the editor filling the card; or 자료.
struct DocsPage: View {
  @Environment(\.palette) var p
  @ObservedObject var d: DocsModel
  @ObservedObject var m: DashboardModel
  var snapshot = false
  var body: some View {
    if d.pane == .imports {
      ImportsPage(i: m.imports, m: m, snapshot: snapshot)
    } else {
      editor
    }
  }

  var editor: some View {
    VStack(spacing: 0) {
      if let n = notice {
        HStack(spacing: 8) {
          Image(systemName: n.0).font(.system(size: 12)).foregroundStyle(p.mutedFg)
          Text(n.1).font(TS.caption).foregroundStyle(p.mutedFg).lineLimit(2)
          Spacer(minLength: 0)
        }
        .padding(.horizontal, 24).padding(.vertical, 10)
        Hairline()
      }
      CodeEditor(text: $d.text, editable: d.editable)
    }
  }

  var notice: (String, String)? {
    if d.missing {
      return d.editable ? ("doc.badge.plus", "아직 없는 파일 · 저장하면 만들어요 · \(shortPath(d.file.path))") : ("questionmark.folder", "파일이 없어요 · \(shortPath(d.file.path))")
    }
    switch d.file.access {
    case .readOnly(let why): return ("lock", "읽기 전용 · \(why)")
    case .shared(let why): return ("arrow.triangle.2.circlepath", "\(why) · 저장할 때 바뀐 게 있으면 알려 줘요 · \(d.file.applies)")
    case .edit: return d.file.applies.isEmpty ? nil : ("info.circle", "\(shortPath(d.file.path)) · \(d.file.applies)")
    }
  }
}

func shortPath(_ path: String) -> String { path.replacingOccurrences(of: NSHomeDirectory(), with: "~") }

/// The section panel for 문서: the files by group; the open one carries a dot while it has unsaved changes. Then 자료.
struct DocsPanelItems: View {
  @Environment(\.palette) var p
  @ObservedObject var d: DocsModel
  /// Imported documents, and how many still wait for their summary.
  var imported = 0
  var pending = 0
  var body: some View {
    let groups = DocFile.all.reduce(into: [String]()) { if !$0.contains($1.group) { $0.append($1.group) } }
    ForEach(groups, id: \.self) { g in
      Text(g).font(TS.captionMedium).foregroundStyle(p.mutedFg).padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 4)
      ForEach(DocFile.all.filter { $0.group == g }) { f in
        SideItem(
          icon: icon(f), label: f.title, trailing: d.file == f && d.dirty ? "●" : readOnly(f) ? "읽기 전용" : "",
          trailingColor: d.file == f && d.dirty ? p.fg : nil, selected: d.pane == .file && d.file == f
        ) { d.open(f.id) }
      }
    }
    Text("자료").font(TS.captionMedium).foregroundStyle(p.mutedFg).padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 4)
    SideItem(
      icon: "tray.and.arrow.down", label: "설계 문서·회의록", trailing: pending > 0 ? "요약 중 \(pending)" : imported > 0 ? "\(imported)" : "",
      selected: d.pane == .imports
    ) { d.openImports() }
  }
  func readOnly(_ f: DocFile) -> Bool { if case .readOnly = f.access { return true } else { return false } }
  func icon(_ f: DocFile) -> String {
    if f.json { return "curlybraces" }
    if case .readOnly = f.access { return "lock.doc" }
    return "doc.text"
  }
}

/// The header for 문서: file title (dot while unsaved), the last save's outcome, then reload · revert · 저장 (⌘S). For
/// 자료: its title and the ways to add one.
struct DocsHeader: View {
  @Environment(\.palette) var p
  @ObservedObject var d: DocsModel
  @ObservedObject var i: ImportsModel
  var body: some View {
    if d.pane == .imports {
      HStack(spacing: 8) {
        Text("설계 문서·회의록").font(TS.bodyMedium).foregroundStyle(p.fg)
        Spacer()
        TextButton(text: "파일 넣기", icon: "doc.badge.plus") { i.pick() }.disabled(!i.available || i.reading != nil)
        TextButton(text: "글 붙여넣기", icon: "doc.on.clipboard") { i.paste() }.disabled(!i.available)
        TextButton(text: "링크 넣기", icon: "link") { i.addLink() }.disabled(!i.available || i.reading != nil)
      }
    } else {
      fileHeader
    }
  }

  var fileHeader: some View {
    HStack(spacing: 8) {
      Text(d.file.title).font(TS.bodyMedium).foregroundStyle(p.fg)
      if d.dirty { Circle().fill(p.fg).frame(width: 6, height: 6).help("저장하지 않은 수정") }
      Spacer()
      if d.saving {
        Text("저장 중…").font(TS.caption).foregroundStyle(p.mutedFg)
      } else if let n = d.note {
        Text(n.0).font(TS.caption).foregroundStyle(p.attention(n.1) ?? p.mutedFg).lineLimit(1).truncationMode(.middle)
      }
      IconButton(icon: "arrow.clockwise", help: "디스크에서 다시 불러오기") { d.reload() }
      if d.editable {
        TextButton(text: "되돌리기") { d.revert() }.disabled(!d.dirty).opacity(d.dirty ? 1 : 0.4)
        TextButton(text: "저장", icon: "square.and.arrow.down") { d.save() }.disabled(!d.dirty || d.saving).opacity(d.dirty ? 1 : 0.4)
          .help("저장 (⌘S)")
      }
    }
  }
}
