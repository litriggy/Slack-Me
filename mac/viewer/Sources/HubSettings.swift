// 설정 › 지식 폴더: what is not a plain config value. The location control (choose a folder, open it in Finder, the
// folder rules checked as the owner types — the save tool checks again and has the last word), what the bot's last pass
// did (state/hub.json), and the AGENTS.md line (offered, never written silently; same flow as the session records' line in
// Sessions.swift). PLAN §10: the folder is for Claude Code; Slack answers read only the bot's vetted copy knowledge/hub/,
// which that line names. The first-run guide (Onboarding.swift) uses the same pieces.

import AppKit
import SwiftUI

extension SettingsModel {
  /// knowledge.chatDecisions.projects as the form has it now (edits included).
  var projectRoots: [String] { (field("knowledge.chatDecisions.projects").flatMap { value($0) } as? [Any])?.compactMap { $0 as? String } ?? [] }

  /// The folder rules for `dir` against this install (its data root, the work projects).
  func hubCheck(_ dir: String, projects: [String]? = nil) -> Hub.Check {
    Hub.check(dir: dir, home: AppPaths.home, dataRoot: AppPaths.dataRoot, projectRoots: projects ?? projectRoots)
  }

  /// The folder's root when the SAVED config has it on and its location passes the rules; nil otherwise.
  var savedHubRoot: String? {
    guard jsonGet(original, ["hub", "enabled"]) as? Bool == true else { return nil }
    let dir = jsonGet(original, ["hub", "dir"]) as? String ?? Hub.defaultDir
    let saved = (jsonGet(original, ["knowledge", "chatDecisions", "projects"]) as? [Any])?.compactMap { $0 as? String } ?? []
    guard hubCheck(dir, projects: saved).usable else { return nil }
    return Hub.root(dir: dir, home: AppPaths.home)
  }

  /// Whether the AGENTS.md line should be offered: the Swift bot, the folder on (the bot keeps its copy only then), and
  /// AGENTS.md without the line (an older one, e.g. naming the owner's folder, is offered to be replaced).
  var offersHubPointer: Bool {
    guard AppPaths.engine == .swift, savedHubRoot != nil else { return false }
    let text = FileManager.default.contents(atPath: DocFile.find("rules").path).map { String(decoding: $0, as: UTF8.self) } ?? ""
    return Hub.pointerAdded(to: text) != nil
  }

  /// Shows the line, then saves AGENTS.md through the save tool (doc "agents": base sha, egress gate, backup).
  func addHubPointer() {
    guard savedHubRoot != nil else { return }
    let path = DocFile.find("rules").path
    let data = FileManager.default.contents(atPath: path) ?? Data()
    let text = String(decoding: data, as: UTF8.self)
    guard let next = Hub.pointerAdded(to: text) else {
      hubPointerNote = ("이미 들어 있어요", .ok)
      return
    }
    NSApp.activate(ignoringOtherApps: true)
    let a = NSAlert()
    a.messageText = "답변 규칙(AGENTS.md)에 한 줄 넣을까요?"
    let replaces = Hub.lineMarks.contains { text.contains($0) } ? " 예전 안내 줄(지식 폴더를 가리키던 줄)은 이 줄로 바꿔요." : ""
    a.informativeText = "Slack 답변 모델이 봇이 정리한 사본(knowledge/hub)을 찾을 수 있게 이 줄을 넣어요. 내 지식 폴더는 답변에 쓰이지 않아요.\(replaces) 다른 줄은 그대로예요.\n\n\(Hub.agentsLine)"
    a.addButton(withTitle: "넣기")
    a.addButton(withTitle: "취소")
    guard a.runModal() == .alertFirstButtonReturn else { return }
    BotScript.run(["kind": "doc", "file": "agents", "baseSha": sha256Hex(data), "text": next]) { [weak self] reply in
      self?.hubPointerNote = reply["ok"] as? Bool == true ? ("넣었어요 · 다음 답변부터 반영", .ok) : ((reply["error"] as? String) ?? "넣지 못했어요", .bad)
    }
  }
}

/// A folder picked in a panel, as the config keeps it ("~/…" under home); nil when cancelled.
@MainActor
func chooseHubFolder(current: String) -> String? {
  NSApp.activate(ignoringOtherApps: true)
  let panel = NSOpenPanel()
  panel.canChooseFiles = false
  panel.canChooseDirectories = true
  panel.canCreateDirectories = true
  panel.allowsMultipleSelection = false
  panel.prompt = "선택"
  panel.message = "지식 폴더로 쓸 폴더 · 봇 데이터 폴더와 작업 프로젝트 밖, 공백 없는 경로"
  // Start at the nearest folder that exists on the way to the current one.
  var start = Hub.root(dir: current, home: AppPaths.home) ?? AppPaths.home
  while start != "/" && !FileManager.default.fileExists(atPath: start) { start = (start as NSString).deletingLastPathComponent }
  panel.directoryURL = URL(fileURLWithPath: start)
  guard panel.runModal() == .OK, let url = panel.url else { return nil }
  return Hub.tilde(url.path, home: AppPaths.home)
}

/// The folder in Finder, when it exists.
func openHubFolder(_ dir: String) {
  guard let root = Hub.root(dir: dir, home: AppPaths.home), FileManager.default.fileExists(atPath: root) else { return }
  NSWorkspace.shared.open(URL(fileURLWithPath: root))
}

func hubFolderExists(_ dir: String) -> Bool { Hub.root(dir: dir, home: AppPaths.home).map { FileManager.default.fileExists(atPath: $0) } ?? false }

/// 위치: the path (typed or chosen), 선택… / 기본 위치 / Finder, and the rules' verdict under it.
struct HubDirControl: View {
  @Environment(\.palette) var p
  @ObservedObject var s: SettingsModel
  let f: Field

  var body: some View {
    let dir = s.value(f) as? String ?? Hub.defaultDir
    let verdict = s.hubCheck(dir)
    let exists = hubFolderExists(dir)
    VStack(alignment: .trailing, spacing: 6) {
      UnitField(text: dir, unit: "", generation: s.generation) { s.set(f, $0) }
      HStack(spacing: 6) {
        TextButton(text: "선택…", icon: "folder") { if let d = chooseHubFolder(current: dir) { s.setFromOutside(f, d) } }
        if dir != Hub.defaultDir { TextButton(text: "기본 위치") { s.setFromOutside(f, Hub.defaultDir) } }
        IconButton(icon: "arrow.up.forward.square", help: exists ? "Finder에서 열기" : "아직 없는 폴더예요 · 봇이 처음 정리할 때 만들어요") { openHubFolder(dir) }
          .disabled(!exists).opacity(exists ? 1 : 0.4)
      }
      HubVerdict(verdict: verdict, exists: exists)
      if s.changed(f), jsonGet(s.original, ["hub", "enabled"]) as? Bool == true {
        Text("저장하면 새 위치에 정리해요 · 예전 폴더는 그대로 남아요").font(TS.caption).foregroundStyle(p.mutedFg).multilineTextAlignment(.trailing)
      }
    }
  }
}

/// The rules' verdict on a location, one caption line.
struct HubVerdict: View {
  @Environment(\.palette) var p
  let verdict: Hub.Check
  let exists: Bool
  var body: some View {
    HStack(spacing: 5) {
      switch verdict {
      case .ok:
        Image(systemName: "checkmark.circle").font(.system(size: 11)).foregroundStyle(p.mutedFg)
        Text(exists ? "쓸 수 있어요" : "쓸 수 있어요 · 아직 없는 폴더라 봇이 만들어요").font(TS.caption).foregroundStyle(p.mutedFg)
      case .warn(let m):
        Image(systemName: "exclamationmark.triangle").font(.system(size: 11)).foregroundStyle(p.warning)
        Text(m).font(TS.caption).foregroundStyle(p.warning)
      case .refuse(let m):
        Image(systemName: "xmark.circle").font(.system(size: 11)).foregroundStyle(p.destructive)
        Text(m).font(TS.caption).foregroundStyle(p.destructive)
      }
    }
    .multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
  }
}

/// The rows under the 지식 폴더 fields.
struct HubRows: View {
  @Environment(\.palette) var p
  @ObservedObject var s: SettingsModel
  @ObservedObject var m: DashboardModel

  var body: some View {
    Hairline()
    row("정리 상태", "봇이 마지막으로 폴더를 정리한 때와 프로젝트별로 모은 것") { status }
    if s.offersHubPointer || s.hubPointerNote != nil {
      Hairline()
      row("답변 규칙 안내", "답변 모델이 봇이 정리한 사본(knowledge/hub)을 찾도록 AGENTS.md에 한 줄을 넣어요 (보여 주고 물어본 뒤에만)") {
        VStack(alignment: .trailing, spacing: 6) {
          if s.offersHubPointer { TextButton(text: "한 줄 넣기", icon: "text.badge.plus") { s.addHubPointer() } }
          if let n = s.hubPointerNote {
            Text(n.0).font(TS.caption).foregroundStyle(p.attention(n.1) ?? p.mutedFg).multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
          }
        }
      }
    }
  }

  @ViewBuilder var status: some View {
    if AppPaths.engine != .swift {
      Text("Swift 봇에서 쓸 수 있어요 (config/bot-launch.json engine)").font(TS.caption).foregroundStyle(p.mutedFg).multilineTextAlignment(.trailing)
    } else if let h = m.files.hub {
      VStack(alignment: .trailing, spacing: 4) {
        Text("마지막 정리 \(ago(msDate(h.lastRunAt), now: m.now)) · 프로젝트 \(h.projects.filter { $0.label != Hub.teamLabel }.count)개").font(TS.label).foregroundStyle(p.fg)
        ForEach(Array(h.projects.enumerated()), id: \.offset) { _, pr in
          let name = HubState.projectName(pr.label)
          Text(pr.counts.isEmpty ? name : "\(name) · \(HubState.text(pr.counts))").font(TS.caption).foregroundStyle(p.mutedFg)
            .lineLimit(2).multilineTextAlignment(.trailing)
        }
        if !h.skipped.isEmpty { Text("건너뜀 · \(HubState.text(h.skipped))").font(TS.caption).foregroundStyle(p.mutedFg) }
        ForEach(Array(h.warnings.enumerated()), id: \.offset) { _, w in
          Text(w).font(TS.caption).foregroundStyle(p.warning).multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
        }
        ForEach(Array(h.previousDirs.enumerated()), id: \.offset) { _, d in
          Text("예전 폴더는 그대로 남아 있어요 · \(shortPath(d))").font(TS.caption).foregroundStyle(p.mutedFg).multilineTextAlignment(.trailing)
        }
      }
    } else {
      Text("아직 정리 전이에요").font(TS.label).foregroundStyle(p.mutedFg)
    }
  }

  func row<C: View>(_ label: String, _ help: String, @ViewBuilder _ control: () -> C) -> some View {
    HStack(alignment: .top, spacing: 16) {
      VStack(alignment: .leading, spacing: 3) {
        Text(label).font(TS.body).foregroundStyle(p.fg)
        Text(help).font(TS.caption).foregroundStyle(p.mutedFg).fixedSize(horizontal: false, vertical: true)
      }
      .frame(width: 260, alignment: .leading)
      Spacer(minLength: 0)
      control().frame(maxWidth: 360, alignment: .trailing)
    }
    .padding(.horizontal, 16).padding(.vertical, 12)
  }
}
