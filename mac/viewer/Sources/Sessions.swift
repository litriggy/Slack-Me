// 설정 › 작업 기록: what is not a config value. The Claude Code hook that queues coding sessions (slackme-save's
// claude-hooks op: status, then install or remove only after the exact entries were shown and accepted), the bot's own
// record of its runs (state/session-memory.json: last run, sessions, the warning of lead decision L1), and the AGENTS.md
// pointer line (offered, never written silently; plan §11.F). The hook and the records belong to the Swift bot: with the
// node engine the row says so and offers nothing. Test runs (fixtures, snapshots) never run the save tool from here.

import AppKit
import SwiftUI

extension SettingsModel {
  /// claude-hooks status (reads ~/.claude/settings.json through slackme-save; never its contents, only states).
  func refreshHooks() {
    guard AppPaths.engine == .swift, !Env.isTestRun(), !Env.snapshot else { return }
    BotScript.run(["kind": "claude-hooks", "action": "status"]) { [weak self] reply in
      guard let self else { return }
      self.hooks = HooksStatus.parse(reply)
      if self.hooks == nil { self.hooksNote = ((reply["error"] as? String) ?? "훅 상태를 읽지 못했어요", .bad) }
    }
  }

  /// "install" | "remove", after the exact entry (or command) was shown; the save tool refuses if the file changed since
  /// the status it was shown from.
  func changeHooks(_ action: String) {
    guard let h = hooks, !hooksBusy else { return }
    NSApp.activate(ignoringOtherApps: true)
    let a = NSAlert()
    let c = h.confirmation(action)
    a.messageText = c.title
    a.informativeText = c.text
    a.addButton(withTitle: c.button)
    a.addButton(withTitle: "취소")
    guard a.runModal() == .alertFirstButtonReturn else { return }
    hooksBusy = true
    hooksNote = nil
    BotScript.run(["kind": "claude-hooks", "action": action, "baseSha": h.sha]) { [weak self] reply in
      guard let self else { return }
      self.hooksBusy = false
      if reply["ok"] as? Bool == true {
        let changed = (reply["changed"] as? [String]) ?? []
        self.hooksNote = (changed.isEmpty ? "바꿀 것이 없었어요" : action == "install" ? "설치했어요" : "뺐어요", .ok)
        self.hooks = HooksStatus.parse(reply) ?? self.hooks
      } else if reply["conflict"] as? Bool == true {
        self.hooksNote = ("그 사이 파일이 바뀌었어요 · 다시 확인해 주세요", .warn)
        self.refreshHooks()
      } else {
        self.hooksNote = ((reply["error"] as? String) ?? "바꾸지 못했어요", .bad)
      }
    }
  }

  /// Whether the pointer line should be offered: records on, for the answering model, and AGENTS.md without the line.
  var offersPointer: Bool {
    guard jsonGet(original, ["sessionMemory", "enabled"]) as? Bool == true, jsonGet(original, ["sessionMemory", "audience"]) as? String != "owner"
    else { return false }
    let text = FileManager.default.contents(atPath: DocFile.find("rules").path).map { String(decoding: $0, as: UTF8.self) } ?? ""
    return AgentsPointer.added(to: text) != nil
  }

  /// Shows the line, then saves AGENTS.md through the save tool (doc "agents": base sha, egress gate, backup).
  func addPointer() {
    let path = DocFile.find("rules").path
    let data = FileManager.default.contents(atPath: path) ?? Data()
    guard let next = AgentsPointer.added(to: String(decoding: data, as: UTF8.self)) else {
      pointerNote = ("이미 들어 있어요", .ok)
      return
    }
    NSApp.activate(ignoringOtherApps: true)
    let a = NSAlert()
    a.messageText = "답변 규칙(AGENTS.md)에 한 줄 넣을까요?"
    a.informativeText = "답변 모델이 작업 기록을 찾을 수 있게 이 줄을 넣어요. 다른 줄은 그대로예요.\n\n\(AgentsPointer.line)"
    a.addButton(withTitle: "넣기")
    a.addButton(withTitle: "취소")
    guard a.runModal() == .alertFirstButtonReturn else { return }
    BotScript.run(["kind": "doc", "file": "agents", "baseSha": sha256Hex(data), "text": next]) { [weak self] reply in
      self?.pointerNote = reply["ok"] as? Bool == true ? ("넣었어요 · 다음 답변부터 반영", .ok) : ((reply["error"] as? String) ?? "넣지 못했어요", .bad)
    }
  }
}

/// The rows under the 작업 기록 fields.
struct SessionRows: View {
  @Environment(\.palette) var p
  @ObservedObject var s: SettingsModel
  @ObservedObject var m: DashboardModel

  var body: some View {
    Hairline()
    row("세션 기록·작업 참고 훅", HookControls.help) { HookControls(s: s) }
      .onAppear { s.refreshHooks() }
    Hairline()
    row("기록 상태", "봇이 마지막으로 정리한 때와 기록된 세션 수") { statusText }
    if s.offersPointer || s.pointerNote != nil {
      Hairline()
      row("답변 규칙 안내", "답변 모델이 작업 기록을 찾도록 AGENTS.md에 한 줄을 넣어요 (보여 주고 물어본 뒤에만)") {
        VStack(alignment: .trailing, spacing: 6) {
          if s.offersPointer { TextButton(text: "한 줄 넣기", icon: "text.badge.plus") { s.addPointer() } }
          if let n = s.pointerNote { note(n) }
        }
      }
    }
  }

  @ViewBuilder var statusText: some View {
    if let mem = m.files.sessionMemory {
      VStack(alignment: .trailing, spacing: 4) {
        Text("마지막 정리 \(ago(msDate(mem.lastRunAt), now: m.now)) · 세션 \(mem.sessions)개").font(TS.label).foregroundStyle(p.fg)
        if let w = mem.warningText(now: m.now) { Text(w).font(TS.caption).foregroundStyle(p.warning) }
      }
    } else {
      Text("아직 기록 없음").font(TS.label).foregroundStyle(p.mutedFg)
    }
  }

  func note(_ n: (String, Level)) -> some View {
    Text(n.0).font(TS.caption).foregroundStyle(p.attention(n.1) ?? p.mutedFg).multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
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

/// The Claude Code hook's state and its 설치 / 다시 설치 / 빼기 (each after the exact entry or command was shown), as
/// 설정 › 작업 기록 and the first-run guide show it.
struct HookControls: View {
  @Environment(\.palette) var p
  @ObservedObject var s: SettingsModel
  /// Left-aligned (the first-run guide) instead of a settings row's right edge.
  var leading = false

  static let help = "Claude Code가 세션을 끝내거나 압축할 때 봇에 알리고, 작업 프로젝트에서 세션을 시작할 때 지식 폴더를 한 줄로 알려 줘요 (~/.claude/settings.json)"

  var body: some View {
    let align: TextAlignment = leading ? .leading : .trailing
    if AppPaths.engine != .swift {
      Text("Swift 봇에서 쓸 수 있어요 (config/bot-launch.json engine)").font(TS.caption).foregroundStyle(p.mutedFg).multilineTextAlignment(align)
    } else {
      VStack(alignment: leading ? .leading : .trailing, spacing: 8) {
        if let h = s.hooks {
          HStack(spacing: 6) {
            Image(systemName: h.installed ? "checkmark.circle" : "exclamationmark.circle").font(.system(size: 12))
              .foregroundStyle(h.installed ? p.mutedFg : p.warning)
            Text(h.summary).font(TS.label).foregroundStyle(h.installed ? p.fg : p.warning).lineLimit(3).multilineTextAlignment(align)
          }
          if h.warnings.contains("disableAllHooks") {
            Text("Claude Code 설정에서 모든 훅이 꺼져 있어요 (disableAllHooks)").font(TS.caption).foregroundStyle(p.warning)
          }
          if !h.binaryExists { Text("slackme-guard가 없어요 · \(shortPath(h.binary))").font(TS.caption).foregroundStyle(p.warning) }
          if !h.installed && !h.canInstall {
            Text("저장 도구가 SessionStart 항목을 알려 주지 않아 설치를 미뤄요 · 봇을 새로 받은 뒤 다시 확인해 주세요").font(TS.caption).foregroundStyle(p.warning)
              .multilineTextAlignment(align).fixedSize(horizontal: false, vertical: true)
          }
          HStack(spacing: 8) {
            if !h.installed && h.canInstall { TextButton(text: h.installLabel, icon: "plus.circle") { s.changeHooks("install") } }
            if h.events.values.contains(where: { $0 != "none" }) { TextButton(text: "빼기", icon: "minus.circle") { s.changeHooks("remove") } }
            IconButton(icon: "arrow.clockwise", help: "다시 확인") { s.refreshHooks() }
          }
          .disabled(s.hooksBusy).opacity(s.hooksBusy ? 0.4 : 1)
        } else {
          Text("확인 중…").font(TS.label).foregroundStyle(p.mutedFg)
        }
        if s.hooksBusy {
          Text("바꾸는 중…").font(TS.caption).foregroundStyle(p.mutedFg)
        } else if let n = s.hooksNote {
          Text(n.0).font(TS.caption).foregroundStyle(p.attention(n.1) ?? p.mutedFg).multilineTextAlignment(align).fixedSize(horizontal: false, vertical: true)
        }
      }
    }
  }
}
