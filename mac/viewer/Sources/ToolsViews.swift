// 설정 › 도구's views (the rules and the model are in Tools.swift): one card per tool — its icon, name, version, one line,
// status chips, its tools as 답변 중에 써요 / ✅ 후 실행, 편집 and 빼기 — then where to drop a package (or pick one, or add a
// plain server by its command), and the sheet that adds or edits one: what it is and the exact command it runs, the
// guide, the quarantine question, its settings, 도구 목록 확인 and a choice per tool, its keys, 추가.
// Offscreen (--tools-snapshot) the drop target and the sheet are drawn without their platform parts.

import AppKit
import SwiftUI
import UniformTypeIdentifiers

let toolSettingsSection = SettingsSection(
  id: "tools", title: "도구", icon: "wrench.and.screwdriver",
  about: "봇이 쓰는 도구(MCP 서버)예요. 도구 패키지를 끌어다 놓으면 무엇을 실행하는지 보여 주고, 고른 대로 바로 저장해요 (Swift 봇)", fields: [])

/// A package's icon file (≤ 1 MB, read once); nil: the glyph.
@MainActor
enum ToolIcons {
  private static var cache: [String: NSImage] = [:]
  private static var missing: Set<String> = []
  static func image(_ file: String?) -> NSImage? {
    guard let file else { return nil }
    if let i = cache[file] { return i }
    if missing.contains(file) { return nil }
    var dir: ObjCBool = false
    let size = ((try? FileManager.default.attributesOfItem(atPath: file))?[.size] as? NSNumber)?.intValue ?? .max
    guard FileManager.default.fileExists(atPath: file, isDirectory: &dir), !dir.boolValue, size <= 1 << 20, let img = NSImage(contentsOfFile: file) else {
      missing.insert(file)
      return nil
    }
    cache[file] = img
    return img
  }
}

// MARK: - The section

/// 설정 › 도구, in the settings card in place of fields.
struct ToolsSettingsView: View {
  @Environment(\.palette) var p
  @ObservedObject var s: SettingsModel
  @ObservedObject var t: ToolsModel
  @State private var targeted = false

  init(s: SettingsModel) {
    _s = ObservedObject(wrappedValue: s)
    _t = ObservedObject(wrappedValue: s.tools)
    s.tools.bind(s)
  }

  var body: some View {
    if Env.snapshot {
      content
    } else {
      content
        .onAppear { t.refresh() }
        .onDrop(of: [UTType.fileURL], isTargeted: $targeted) { providers in
          guard t.available, t.flow == nil, let first = providers.first else { return false }
          _ = first.loadObject(ofClass: URL.self) { url, _ in
            guard let url else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { t.dropped(url) } }
          }
          return true
        }
        .sheet(isPresented: Binding(get: { t.flow != nil }, set: { if !$0 { t.close() } })) { Themed { ToolSheet(t: t) } }
    }
  }

  var content: some View {
    let cards = t.cards()
    return VStack(spacing: 0) {
      if let n = notice {
        HStack(spacing: 8) {
          Image(systemName: "info.circle").font(.system(size: 12)).foregroundStyle(p.mutedFg)
          Text(n).font(TS.caption).foregroundStyle(p.fg).fixedSize(horizontal: false, vertical: true)
          Spacer(minLength: 8)
          if case .failed = t.listState { TextButton(text: "다시 불러오기", icon: "arrow.clockwise") { t.refresh() } }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(p.muted.opacity(0.6))
        Hairline()
      }
      ForEach(cards) { c in
        ToolCardView(
          card: c, icon: ToolIcons.image(c.path.map { $0 + "/icon.png" }), busy: t.removing == c.id,
          edit: c.managed && t.available ? { t.edit(c) } : nil, remove: { t.remove(c) },
          pointer: c.guide && t.pointerMissing ? { t.addPointer() } : nil)
        Hairline()
      }
      if cards.isEmpty {
        HStack(spacing: 8) {
          if t.listState == .loading { Spinner() }
          Text(t.listState == .loading ? "도구를 불러오는 중…" : "아직 없어요 · 도구 패키지를 아래에 끌어다 놓으면 추가해요").font(TS.caption).foregroundStyle(p.mutedFg)
          Spacer()
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        Hairline()
      }
      addZone.padding(12)
      Hairline()
      Text(ToolRules.explain).font(TS.caption).foregroundStyle(p.mutedFg).fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.vertical, 10)
    }
  }

  /// Why packages cannot be added here (nil: they can).
  var notice: String? {
    if !t.fx.botReady() { return ToolRules.swiftOnly }
    switch t.listState {
    case .unsupported: return ToolRules.unsupported
    case .failed(let why): return "도구 목록을 읽지 못했어요 · \(why)"
    default: return nil
    }
  }

  var addZone: some View {
    let canAdd = t.available
    return VStack(spacing: 8) {
      Image(systemName: "shippingbox").font(.system(size: 18)).foregroundStyle(targeted ? p.brand : p.mutedFg)
      Text("도구 패키지를 여기에 끌어다 놓아요").font(TS.body).foregroundStyle(canAdd ? p.fg : p.mutedFg)
      HStack(spacing: 8) {
        TextButton(text: "파일 고르기…", icon: "folder.badge.plus") { pick() }.disabled(!canAdd).opacity(canAdd ? 1 : 0.4)
        TextButton(text: "고급: 명령으로 추가", icon: "terminal") { t.openCommand() }.disabled(!t.fx.botReady()).opacity(t.fx.botReady() ? 1 : 0.4)
          .help("패키지 없이 이 맥의 MCP 서버(stdio)를 실행 파일과 인수로 추가해요")
      }
      Text(".slackmetool 폴더나 그 .zip · 추가하기 전에 실행할 명령과 도구를 보여 줘요 · 인터넷에서 받은 프로그램은 허용해야 실행해요")
        .font(TS.caption).foregroundStyle(p.mutedFg).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
      if let n = t.note {
        Text(n.0).font(TS.caption).foregroundStyle(p.attention(n.1) ?? p.mutedFg).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
      }
      if let n = t.pointerNote {
        Text(n.0).font(TS.caption).foregroundStyle(p.attention(n.1) ?? p.mutedFg).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
      }
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 18).padding(.horizontal, 16)
    .background(targeted ? p.brand.opacity(0.06) : p.canvas, in: RoundedRectangle(cornerRadius: 8))
    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(targeted ? p.brand : p.surfaceBorder, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
  }

  func pick() {
    guard t.available, t.flow == nil else { return }
    NSApp.activate(ignoringOtherApps: true)
    let panel = NSOpenPanel()
    panel.canChooseFiles = true
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = false
    panel.allowedContentTypes = [.zip, .folder]
    panel.prompt = "추가"
    panel.message = "도구 패키지 (.slackmetool 폴더나 그 .zip)"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    t.dropped(url)
  }
}

/// One tool: icon, name, version, chips, one line, its tools by mode; 편집 and 빼기.
struct ToolCardView: View {
  @Environment(\.palette) var p
  let card: ToolCard
  let icon: NSImage?
  let busy: Bool
  let edit: (() -> Void)?
  let remove: () -> Void
  /// 답변 규칙 lacks the line that points answers at this tool's guide: a quiet note with 넣기.
  var pointer: (() -> Void)? = nil

  var body: some View {
    HStack(alignment: .top, spacing: 12) {
      ToolIcon(image: icon, size: 32)
      VStack(alignment: .leading, spacing: 5) {
        HStack(spacing: 6) {
          Text(card.name).font(TS.labelMedium).foregroundStyle(p.fg).lineLimit(1)
          if !card.version.isEmpty { Text(card.version).font(TS.caption.monospacedDigit()).foregroundStyle(p.faint).lineLimit(1) }
          ForEach(card.statuses, id: \.self) { ToolChip(status: $0) }
        }
        if !card.description.isEmpty {
          Text(card.description).font(TS.caption).foregroundStyle(p.mutedFg).lineLimit(2).fixedSize(horizontal: false, vertical: true)
        }
        if !card.managed, let c = card.command {
          Text("직접 설정한 서버 · \(c)").font(TS.caption).foregroundStyle(p.faint).lineLimit(1).truncationMode(.middle)
        }
        if !card.read.isEmpty { group("답변 중에 써요", card.read) }
        if !card.approval.isEmpty { group("✅ 후 실행", card.approval) }
        if card.read.isEmpty && card.approval.isEmpty {
          Text(card.managed ? "쓰는 도구가 없어요 · 편집에서 골라 주세요" : "쓰는 도구가 없어요").font(TS.caption).foregroundStyle(p.faint)
        }
        if let pointer {
          HStack(spacing: 2) {
            Image(systemName: "text.badge.plus").font(.system(size: 10)).foregroundStyle(p.faint)
            Text(ToolRules.guideMissing + " ·").font(TS.caption).foregroundStyle(p.faint).padding(.leading, 3)
            TextButton(text: "넣기", action: pointer).help(ToolRules.guideLine)
          }
        }
      }
      Spacer(minLength: 8)
      HStack(spacing: 2) {
        if busy { Spinner(size: 10).padding(.trailing, 4) }
        if let edit { TextButton(text: "편집", icon: "slider.horizontal.3", action: edit) }
        TextButton(text: "빼기", icon: "trash", action: remove).disabled(busy)
      }
    }
    .padding(.horizontal, 16).padding(.vertical, 12)
  }

  func group(_ title: String, _ names: [String]) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 8) {
      Text(title).font(TS.captionMedium).foregroundStyle(p.mutedFg).frame(width: 84, alignment: .leading)
      Text(names.joined(separator: "  ")).font(.system(size: 12, design: .monospaced)).foregroundStyle(p.fg).fixedSize(horizontal: false, vertical: true)
    }
  }
}

struct ToolChip: View {
  @Environment(\.palette) var p
  let status: ToolStatus
  var body: some View {
    let c = p.attention(status.level) ?? p.mutedFg
    Text(status.label).font(.system(size: 11, weight: .medium)).foregroundStyle(c).lineLimit(1)
      .padding(.horizontal, 6).padding(.vertical, 1.5)
      .background(status.level == .neutral ? p.muted : c.opacity(0.12), in: Capsule())
  }
}

struct ToolIcon: View {
  @Environment(\.palette) var p
  let image: NSImage?
  var size: CGFloat = 32
  var body: some View {
    Group {
      if let image {
        Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
      } else {
        Image(systemName: "wrench.and.screwdriver").font(.system(size: size * 0.42)).foregroundStyle(p.mutedFg)
      }
    }
    .frame(width: size, height: size)
    .background(p.muted, in: RoundedRectangle(cornerRadius: size * 0.22))
    .clipShape(RoundedRectangle(cornerRadius: size * 0.22))
  }
}

// MARK: - The sheet

/// 추가 / 편집 (and 고급), driven by ToolsModel.flow.
struct ToolSheet: View {
  @Environment(\.palette) var p
  @ObservedObject var t: ToolsModel
  /// Offscreen: the whole body, unscrolled.
  var snapshot = false

  var body: some View {
    let f = t.flow
    VStack(alignment: .leading, spacing: 0) {
      header(f).padding(.horizontal, 24).padding(.top, 22).padding(.bottom, 16)
      Hairline()
      if let f, [.form, .installing, .saving].contains(f.step), f.mode != .command, !snapshot {
        ScrollView { content(f).padding(24) }.frame(height: 520)
      } else if let f {
        content(f).padding(24)
      }
      Hairline()
      footer(f).padding(.horizontal, 24).padding(.vertical, 14)
    }
    .frame(width: 640)
    .background(p.surface)
  }

  func header(_ f: ToolFlow?) -> some View {
    let pkg = f?.package
    let command = f?.mode == .command
    return HStack(alignment: .top, spacing: 12) {
      ToolIcon(image: pkg.flatMap { ToolIcons.image(ToolRules.iconFile($0.icon, package: $0.path, source: f?.source ?? "")) }, size: 40)
      VStack(alignment: .leading, spacing: 3) {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
          Text(command ? "명령으로 추가" : pkg?.name ?? "도구 패키지").font(.system(size: 16, weight: .semibold)).foregroundStyle(p.fg).lineLimit(1)
          if let v = pkg?.version, !v.isEmpty { Text(v).font(TS.caption.monospacedDigit()).foregroundStyle(p.faint) }
          if let id = pkg?.id { Text(id).font(.system(size: 11, design: .monospaced)).foregroundStyle(p.faint) }
        }
        if command {
          Text("패키지 없이 이 맥의 MCP 서버(stdio)를 실행 파일로 추가해요").font(TS.caption).foregroundStyle(p.mutedFg)
        } else if let d = pkg?.description, !d.isEmpty {
          Text(d).font(TS.caption).foregroundStyle(p.mutedFg).fixedSize(horizontal: false, vertical: true)
        } else if pkg == nil, let src = f?.source {
          Text((src as NSString).lastPathComponent).font(TS.caption).foregroundStyle(p.mutedFg).lineLimit(1).truncationMode(.middle)
        }
        if let f, f.replacing, f.step != .failed {
          let installed = f.package?.installedVersion.map { "설치된 버전 \($0) · " } ?? ""
          Text(installed + (f.current != nil ? "지금 설정으로 열었어요 · 저장하면 새로 설치하고 설정을 바꿔요" : "이미 설치된 도구예요 · 추가하면 새로 설치해요"))
            .font(TS.caption).foregroundStyle(p.faint)
        }
      }
      Spacer(minLength: 0)
    }
  }

  @ViewBuilder func content(_ f: ToolFlow) -> some View {
    switch f.step {
    case .command: ToolCommandForm(t: t, f: f)
    case .inspecting:
      HStack(spacing: 8) {
        Spinner()
        Text("패키지를 살펴보는 중…").font(TS.body).foregroundStyle(p.mutedFg)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    case .failed:
      VStack(alignment: .leading, spacing: 8) {
        Text("이 패키지는 추가할 수 없어요").font(TS.bodyMedium).foregroundStyle(p.fg)
        ForEach(Array(f.errors.enumerated()), id: \.offset) { _, e in line("xmark.circle", e, p.destructive) }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    case .form, .installing, .saving:
      if let pkg = f.package { ToolForm(t: t, f: f, pkg: pkg, snapshot: snapshot) }
    }
  }

  func line(_ icon: String, _ text: String, _ color: Color) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 6) {
      Image(systemName: icon).font(.system(size: 11))
      Text(text).font(TS.caption).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
    }
    .foregroundStyle(color)
  }

  func footer(_ f: ToolFlow?) -> some View {
    let busy = f?.step == .installing || f?.step == .saving
    return HStack(alignment: .center, spacing: 10) {
      if let f, f.step != .failed, !f.errors.isEmpty {
        VStack(alignment: .leading, spacing: 3) {
          ForEach(Array(f.errors.enumerated()), id: \.offset) { _, e in line("exclamationmark.circle", e, p.destructive) }
        }
      } else if busy {
        Spinner()
        Text(f?.step == .installing ? "설치하는 중…" : "저장하는 중…").font(TS.caption).foregroundStyle(p.mutedFg)
      } else if let f, f.step == .form, let b = f.block, !b.isEmpty {
        Text(b).font(TS.caption).foregroundStyle(p.mutedFg).fixedSize(horizontal: false, vertical: true)
      }
      Spacer(minLength: 8)
      if f?.step == .failed {
        PrimaryButton(text: "닫기") { t.close() }
      } else {
        TextButton(text: "취소") { t.close() }.disabled(busy).opacity(busy ? 0.4 : 1)
        if f?.mode == .command {
          PrimaryButton(text: busy ? "저장하는 중…" : "추가", disabled: busy) { t.addCommand() }
        } else {
          let label = busy ? (f?.step == .installing ? "설치하는 중…" : "저장하는 중…") : f?.replacing == true ? "저장" : "추가"
          PrimaryButton(text: label, disabled: f?.installOp == nil || busy) { t.install() }
        }
      }
    }
  }
}

/// The form for a package: what it runs, its guide, the quarantine question, settings, tools, keys.
struct ToolForm: View {
  @Environment(\.palette) var p
  @ObservedObject var t: ToolsModel
  let f: ToolFlow
  let pkg: ToolPackage
  let snapshot: Bool

  var locked: Bool { f.step != .form }

  var body: some View {
    VStack(alignment: .leading, spacing: 20) {
      runs
      if !f.problems.isEmpty {
        VStack(alignment: .leading, spacing: 6) {
          title("고칠 곳", "봇이 패키지에서 찾았어요")
          ForEach(Array(f.problems.enumerated()), id: \.offset) { _, w in note("xmark.circle", w, p.destructive) }
        }
      }
      if pkg.quarantined { quarantine }
      if let g = f.guide { guide(g) }
      if !pkg.settings.isEmpty { settings }
      tools
      if !pkg.secrets.isEmpty { secrets }
    }
    .disabled(locked)
  }

  func title(_ text: String, _ detail: String? = nil) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 8) {
      Text(text).font(TS.title).foregroundStyle(p.fg)
      if let detail { Text(detail).font(TS.caption).foregroundStyle(p.faint) }
    }
  }

  func note(_ icon: String, _ text: String, _ color: Color) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 6) {
      Image(systemName: icon).font(.system(size: 11))
      Text(text).font(TS.caption).fixedSize(horizontal: false, vertical: true)
    }
    .foregroundStyle(color)
  }

  func box<C: View>(@ViewBuilder _ c: () -> C) -> some View {
    VStack(alignment: .leading, spacing: 4) { c() }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, 10).padding(.vertical, 8)
      .background(p.canvas, in: RoundedRectangle(cornerRadius: 6))
      .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(p.surfaceBorder, lineWidth: 1))
  }

  func required() -> some View {
    Text("필수").font(.system(size: 10, weight: .medium)).foregroundStyle(p.mutedFg)
      .padding(.horizontal, 5).padding(.vertical, 1).background(p.muted, in: Capsule())
  }

  /// 실행하는 명령: exactly what the bot will start (the typed values in place), its environment, the signature.
  var runs: some View {
    let shown = ToolRules.preview(pkg, f.values)
    return VStack(alignment: .leading, spacing: 6) {
      title("실행하는 명령", "패키지 안의 프로그램이에요")
      box {
        Text(shown.line).font(.system(size: 12, design: .monospaced)).foregroundStyle(p.fg).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        ForEach(shown.env, id: \.self) { e in
          Text(e).font(.system(size: 12, design: .monospaced)).foregroundStyle(p.mutedFg).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
      }
      HStack(spacing: 10) {
        if let signed = pkg.signed { Text(signed ? "개발자 서명 있음" : "개발자 서명 없음").font(TS.caption).foregroundStyle(p.mutedFg) }
        Text("{{stateDir}}: 이 도구만의 상태 폴더 (봇이 정해요)").font(TS.caption).foregroundStyle(p.faint).opacity(shown.line.contains("{{stateDir}}") ? 1 : 0)
      }
    }
  }

  var quarantine: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 8) {
        Image(systemName: "exclamationmark.shield").font(.system(size: 14)).foregroundStyle(p.warning)
        Text(ToolRules.quarantineQuestion).font(TS.bodyMedium).foregroundStyle(p.fg)
      }
      Text("도구 목록을 확인할 때와 봇이 이 도구를 쓸 때 이 프로그램을 실행해요. 믿을 수 있는 곳에서 받은 것만 허용해 주세요.")
        .font(TS.caption).foregroundStyle(p.mutedFg).fixedSize(horizontal: false, vertical: true)
      RexCheck(text: "실행을 허용해요", on: f.trust) { t.setTrust($0) }
    }
    .padding(12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(p.warning.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(p.warning.opacity(0.35), lineWidth: 1))
  }

  func guide(_ g: String) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      title("안내", "패키지에 든 설명")
      if snapshot {
        box { Text(g).font(TS.caption).foregroundStyle(p.fg).fixedSize(horizontal: false, vertical: true) }
      } else {
        ScrollView { Text(g).font(TS.caption).foregroundStyle(p.fg).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(10) }
          .frame(maxHeight: 130)
          .background(p.canvas, in: RoundedRectangle(cornerRadius: 6))
          .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(p.surfaceBorder, lineWidth: 1))
      }
    }
  }

  var settings: some View {
    VStack(alignment: .leading, spacing: 12) {
      title("설정")
      ForEach(pkg.settings, id: \.key) { s in
        let text = Binding(get: { t.flow?.values[s.key] ?? "" }, set: { t.set(s.key, $0) })
        let typed = f.values[s.key] ?? ""
        VStack(alignment: .leading, spacing: 5) {
          HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(s.label).font(TS.label).foregroundStyle(p.fg)
            if s.required { required() }
            Text(s.multiple ? "\(s.key) · 한 줄에 하나" : s.key).font(.system(size: 11, design: .monospaced)).foregroundStyle(p.faint)
          }
          if s.multiple {
            SetupLines(text: text, placeholder: s.placeholder.isEmpty ? "한 줄에 하나씩" : s.placeholder)
          } else {
            SetupField(text: text, placeholder: s.placeholder, mono: true)
          }
          if !s.help.isEmpty { Text(s.help).font(TS.caption).foregroundStyle(p.mutedFg).fixedSize(horizontal: false, vertical: true) }
          if !typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let e = ToolRules.settingProblem(s, typed) { note("exclamationmark.circle", e, p.warning) }
          if f.unrecovered.contains(s.key) && typed.isEmpty {
            note("questionmark.circle", "지금 설정에서 이 값을 읽지 못했어요 · 다시 넣어 주세요 (비워 두면 이 값 없이 저장해요)", p.warning)
          }
        }
      }
    }
  }

  var tools: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(alignment: .center, spacing: 8) {
        title("도구", f.fromConfig ? "지금 설정 · 설명은 다시 확인하면 보여요" : nil)
        Spacer(minLength: 8)
        if f.probe == .running {
          Spinner()
          Text("확인하는 중…").font(TS.caption).foregroundStyle(p.mutedFg)
        }
        OutlineButton(text: f.probe == .idle ? "도구 목록 확인" : "다시 확인", icon: "list.bullet.rectangle") { t.probe() }
          .disabled(f.probeBlock != nil).opacity(f.probeBlock == nil ? 1 : 0.4)
          .help("설정한 값으로 프로그램을 잠깐 실행해 내놓는 도구를 읽어요")
      }
      if let b = f.probeBlock, !b.isEmpty, f.probe != .running { Text(b).font(TS.caption).foregroundStyle(p.mutedFg) }
      if case .failed(let why) = f.probe {
        ForEach(Array(why.enumerated()), id: \.offset) { _, w in note("xmark.circle", w, p.destructive) }
      }
      ForEach(Array(f.probeWarnings.enumerated()), id: \.offset) { _, w in note("exclamationmark.triangle", w, p.warning) }
      if f.stale { note("arrow.clockwise", "설정이 바뀌었어요 · 도구 목록을 다시 확인해 주세요", p.warning) }
      if f.probe == .idle && f.tools.isEmpty {
        Text("확인하면 이 프로그램이 내놓는 도구와 설명을 보여 주고, 도구마다 어떻게 쓸지 골라요").font(TS.caption).foregroundStyle(p.mutedFg)
      }
      if f.probe == .done && f.tools.isEmpty { Text("이 서버는 도구를 내놓지 않았어요").font(TS.caption).foregroundStyle(p.mutedFg) }
      if !f.readAllowed && !f.tools.isEmpty { note("key", ToolRules.readNeedsNoKeys, p.mutedFg) }
      if !f.tools.isEmpty {
        VStack(spacing: 0) {
          ForEach(Array(f.tools.enumerated()), id: \.element.id) { i, tool in
            if i > 0 { Hairline() }
            toolRow(tool)
          }
        }
        .background(p.canvas, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(p.surfaceBorder, lineWidth: 1))
      }
    }
  }

  func toolRow(_ tool: ProbedTool) -> some View {
    let choices = ToolRules.options(tool.name, pkg)
    let pick = Binding(get: { t.flow?.choices[tool.name] ?? .off }, set: { t.choose(tool.name, $0) })
    return HStack(alignment: .top, spacing: 12) {
      VStack(alignment: .leading, spacing: 2) {
        Text(tool.name).font(.system(size: 12.5, weight: .medium, design: .monospaced)).foregroundStyle(tool.valid ? p.fg : p.mutedFg)
        if !tool.description.isEmpty {
          Text(tool.description).font(TS.caption).foregroundStyle(p.mutedFg).lineLimit(3).fixedSize(horizontal: false, vertical: true)
        }
        if !tool.params.isEmpty { Text("인자: " + tool.params.joined(separator: ", ")).font(TS.caption).foregroundStyle(p.faint).lineLimit(1) }
        if let check = pkg.preflight[tool.name], f.choices[tool.name] == .approval {
          Text("✅ 요청 전에 \(check)로 먼저 확인해요").font(TS.caption).foregroundStyle(p.faint)
        }
        if !tool.valid {
          Text("이름이 규칙에 맞지 않아 쓸 수 없어요").font(TS.caption).foregroundStyle(p.warning)
        } else if choices == [.off] {
          Text(pkg.preflight.values.contains(tool.name) ? "✅ 요청 전에 봇이 확인할 때만 불러요" : "패키지가 선언하지 않은 도구라 쓸 수 없어요")
            .font(TS.caption).foregroundStyle(p.faint)
        }
      }
      Spacer(minLength: 8)
      if choices.count > 1 {
        Seg(items: choices.map { ($0, $0.label) }, selection: pick)
      } else {
        Text(ToolChoice.off.label).font(TS.captionMedium).foregroundStyle(p.faint)
      }
    }
    .padding(.horizontal, 12).padding(.vertical, 9)
  }

  var secrets: some View {
    VStack(alignment: .leading, spacing: 12) {
      title("키", ".env에만 저장해요 · 다시 보여 주지 않아요")
      ForEach(pkg.secrets, id: \.env) { s in
        let typed = f.secretValues[s.env] ?? ""
        let saved = f.secretsSaved.contains(s.env)
        VStack(alignment: .leading, spacing: 5) {
          HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(s.label).font(TS.label).foregroundStyle(p.fg)
            if s.required { required() }
            Text(s.env).font(.system(size: 11, design: .monospaced)).foregroundStyle(p.faint)
            Spacer(minLength: 8)
            if saved {
              Image(systemName: "checkmark.circle").font(.system(size: 11)).foregroundStyle(p.mutedFg)
              Text("저장됨").font(TS.caption).foregroundStyle(p.mutedFg)
            }
          }
          if s.kind == .file {
            HStack(spacing: 8) {
              Text(typed.isEmpty ? (saved ? "바꾸려면 새 파일을 고르세요" : "아직 고르지 않았어요") : typed)
                .font(typed.isEmpty ? TS.caption : .system(size: 12, design: .monospaced)).foregroundStyle(typed.isEmpty ? p.faint : p.fg)
                .lineLimit(1).truncationMode(.middle)
              Spacer(minLength: 8)
              OutlineButton(text: "파일 고르기…", icon: "doc.badge.plus") { pickFile(s.env) }
            }
          } else {
            SetupField(
              text: Binding(get: { t.flow?.secretValues[s.env] ?? "" }, set: { t.setSecret(s.env, $0) }), placeholder: saved ? "바꾸려면 새로 붙여 넣기" : "붙여 넣기",
              secure: true, mono: true)
          }
          if let e = ToolRules.secretProblem(s, typed) { note("exclamationmark.circle", e, p.warning) }
        }
      }
      Text("키는 이 맥의 .env에만 두고, ✅ 후 실행하는 도구를 봇이 직접 실행할 때만 넘겨요 · 답변 모델은 보지 못해요")
        .font(TS.caption).foregroundStyle(p.mutedFg).fixedSize(horizontal: false, vertical: true)
    }
  }

  func pickFile(_ env: String) {
    NSApp.activate(ignoringOtherApps: true)
    let panel = NSOpenPanel()
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = false
    panel.prompt = "고르기"
    panel.message = "키 파일 · 경로만 .env에 저장하고 파일은 읽지 않아요"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    t.setSecret(env, url.path)
  }
}

/// 고급: a plain stdio server by its command — no package, so no tool list: the owner names the tools.
struct ToolCommandForm: View {
  @Environment(\.palette) var p
  @ObservedObject var t: ToolsModel
  let f: ToolFlow

  func bind(_ kp: WritableKeyPath<ToolFlow, String>) -> Binding<String> {
    Binding(get: { t.flow?[keyPath: kp] ?? "" }, set: { v in t.setCommand { $0[keyPath: kp] = v } })
  }

  func field<C: View>(_ label: String, _ help: String? = nil, @ViewBuilder _ c: () -> C) -> some View {
    VStack(alignment: .leading, spacing: 5) {
      Text(label).font(TS.captionMedium).foregroundStyle(p.mutedFg)
      c()
      if let help { Text(help).font(TS.caption).foregroundStyle(p.faint).fixedSize(horizontal: false, vertical: true) }
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      field("실행 파일", "/나 ~/로 시작하는 전체 경로") {
        HStack(spacing: 8) {
          SetupField(text: bind(\.cmdPath), placeholder: "/opt/homebrew/bin/fake-mcp", mono: true)
          OutlineButton(text: "고르기…", icon: "doc.badge.plus") { pick() }
        }
      }
      field("ID", "설정의 mcpServers 이름 · 영문 소문자·숫자·- (도구는 mcp__ID__이름으로 불려요)") {
        SetupField(text: bind(\.cmdId), placeholder: "fake-mcp", mono: true).frame(width: 260)
      }
      field("인수", "한 줄에 하나") { SetupLines(text: bind(\.cmdArgs), placeholder: "--port\n7000") }
      field("답변 중에 쓸 도구", "읽기만 하는 도구 · Claude가 답을 쓰는 동안 바로 불러요") {
        SetupField(text: bind(\.cmdRead), placeholder: "search, read_page", mono: true)
      }
      field("✅ 후 실행할 도구", "내가 ✅로 승인한 뒤에만 봇이 실행해요") { SetupField(text: bind(\.cmdApproval), placeholder: "create_issue", mono: true) }
      HStack(alignment: .firstTextBaseline, spacing: 6) {
        Image(systemName: "info.circle").font(.system(size: 11))
        Text("목록 확인 없음 · 도구 이름을 직접 넣어요: 틀리면 봇이 그 도구를 찾지 못해요 · 키가 필요한 서버는 도구 패키지로 추가해 주세요")
          .font(TS.caption).fixedSize(horizontal: false, vertical: true)
      }
      .foregroundStyle(p.mutedFg)
    }
    .disabled(f.step != .command)
  }

  func pick() {
    NSApp.activate(ignoringOtherApps: true)
    let panel = NSOpenPanel()
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = false
    panel.prompt = "고르기"
    panel.message = "MCP 서버 실행 파일"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    t.setCommand { $0.cmdPath = url.path }
  }
}

#if SLACKME_SELFTEST
// MARK: - Offscreen

/// `SlackMe --tools-snapshot <out.png> [--tools-view section|sheet] [--tools-step review|problems|probed|probed-read|edit|failed|inspecting|command|installing]
/// [--appearance dark]`: the section (in the dashboard, its list from SLACKME_TEST_TOOLS_LIST and its config from
/// SLACKME_TEST_CONFIG) or the sheet at a step with FAKE data, drawn through a window that is never shown (so text fields
/// draw as they do live). Nothing runs or is saved.
@MainActor
func toolsSnapshot(_ out: String, _ args: [String]) -> Bool {
  func arg(_ n: String) -> String? { args.firstIndex(of: n).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
  _ = NSApplication.shared
  NSApp.setActivationPolicy(.prohibited)
  Env.snapshot = true
  let dark = arg("--appearance") == "dark"
  let scheme: ColorScheme = dark ? .dark : .light
  let root: AnyView
  var size: NSSize
  if arg("--tools-view") == "section" {
    let model = DashboardModel(store: Store(live: false))
    model.page = .settings
    model.settings.section = "tools"
    model.settings.tools.fx.botReady = { true }
    // One FAKE tool whose guide the bot keeps, with 답변 규칙 lacking its line: its card shows the quiet note.
    model.settings.tools.fx.guideInstalled = { $0 == "fake-docs" }
    model.settings.tools.fx.agents = { Data("# 답변 규칙 (FAKE)\n".utf8) }
    model.settings.tools.refresh()
    root = AnyView(DashboardRoot(m: model, snapshot: true).environment(\.colorScheme, scheme))
    size = NSSize(width: 1200, height: arg("--height").flatMap(Double.init) ?? 900)
  } else {
    let m = ToolsModel()
    m.fx = .inert
    m.flow = toolsSnapshotFlow(arg("--tools-step") ?? "review")
    let sheet = Themed { ToolSheet(t: m, snapshot: true) }.environment(\.colorScheme, scheme)
    root = AnyView(sheet)
    let fit = NSHostingController(rootView: sheet).sizeThatFits(in: NSSize(width: 640, height: 10_000)).height
    size = NSSize(width: 640, height: min(max(ceil(fit), 200), 4000))
  }
  let host = NSHostingView(rootView: root)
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
  guard let png = rep.representation(using: .png, properties: [:]), (try? png.write(to: URL(fileURLWithPath: out))) != nil else { return false }
  print("tools snapshot: \(out)")
  return true
}

/// `SlackMe --tools-e2e <package> [--set k=v]… [--read a,b] [--approval c] [--edit-set k=v]…`, keys as ENV=value lines on
/// stdin (never on argv), with SLACKME_DATA_ROOT naming a scratch install under the temp folder (never the owner's): 설정 ›
/// 도구 driven through this install's own bot and save tool exactly as the page drives them — 추가 (every question answered
/// yes), its keys, 답변 규칙's line, the list, 편집, 빼기 — one PASS/FAIL line per step. FAKE packages and values only.
@MainActor
func toolsE2E(_ pkg: String, _ args: [String]) -> Bool {
  var ok = true
  func check(_ name: String, _ cond: Bool) {
    print("\(cond ? "PASS" : "FAIL") \(name)")
    ok = ok && cond
  }
  func values(_ flag: String) -> [String] { args.indices.filter { args[$0] == flag && $0 + 1 < args.count }.map { args[$0 + 1] } }
  func pairs(_ flag: String) -> [(String, String)] {
    values(flag).compactMap { v in v.firstIndex(of: "=").map { (String(v[..<$0]), String(v[v.index(after: $0)...])) } }
  }
  func names(_ flag: String) -> [String] { values(flag).flatMap { $0.split(separator: ",").map(String.init) } }
  func wait(_ sec: Double, until: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(sec)
    while Date() < end && !until() { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    return until()
  }
  func json(_ v: Any?) -> String {
    guard let v, let d = try? JSONSerialization.data(withJSONObject: v, options: [.sortedKeys]) else { return "nil" }
    return String(decoding: d, as: UTF8.self)
  }
  var secrets: [(String, String)] = []
  if isatty(0) == 0 {
    while let line = readLine(), let i = line.firstIndex(of: "=") { secrets.append((String(line[..<i]), String(line[line.index(after: i)...]))) }
  }
  let temp = [NSTemporaryDirectory(), "/tmp/", "/private/tmp/", "/private/var/folders/", "/var/folders/"]
  guard ProcessInfo.processInfo.environment[AppPaths.dataRootKey] != nil, temp.contains(where: { AppPaths.dataRoot.hasPrefix($0) }) else {
    print("tools e2e: SLACKME_DATA_ROOT must name a scratch install under the temp folder")
    return false
  }
  print("tools e2e: data root \(AppPaths.dataRoot)")
  _ = NSApplication.shared
  NSApp.setActivationPolicy(.prohibited)
  defer { OnboardRun.stopAll() }
  let s = SettingsModel()
  let m = ToolsModel()
  m.bind(s)
  var asked: [String] = []
  m.fx.confirm = { title, _, _ in
    asked.append(title)
    return true
  }
  m.fx.applied = {}
  check("botReady (the Swift bot)", m.fx.botReady())
  m.refresh()
  check("list read", wait(60) { m.listState != .loading && m.listState != .idle } && m.listState == .ok)
  let lineBefore = !m.pointerMissing

  // 추가
  m.open(pkg)
  check("inspect: the form opens", wait(60) { m.flow?.step != .inspecting } && m.flow?.step == .form)
  guard let p = m.flow?.package else {
    print("  errors \(m.flow?.errors ?? [])")
    return false
  }
  print("  package \(p.id) \(p.version) quarantined=\(p.quarantined) guide=\(p.hasGuideFile) problems=\(m.flow?.problems ?? [])")
  if p.quarantined {
    m.probe()
    check("quarantined: nothing runs before the owner allows it", m.flow?.probe == .idle && m.flow?.probeBlock != nil)
    m.setTrust(true)
  }
  for (k, v) in pairs("--set") { m.set(k, (m.flow?.values[k]).map { $0.isEmpty ? v : $0 + "\n" + v } ?? v) }
  m.probe()
  check("probe: the server's tools", wait(150) { m.flow?.probe != .running } && m.flow?.probe == .done)
  print("  tools \(m.flow?.tools.map(\.name) ?? []) problems \(m.flow?.probeWarnings ?? []) \(m.flow.map { "\($0.probe)" } ?? "")")
  let read = names("--read"), approval = names("--approval")
  for t in m.flow?.tools ?? [] { m.choose(t.name, read.contains(t.name) ? .read : approval.contains(t.name) ? .approval : .off) }
  for (k, v) in secrets { m.setSecret(k, v) }
  print("  block: \(m.flow?.block ?? "none")")
  m.install()
  check("추가: installed and saved, the sheet closed", wait(240) { m.flow == nil || m.flow?.step == .form } && m.flow == nil)
  if let f = m.flow { print("  errors \(f.errors)") }
  print("  note: \(m.note?.0 ?? "-") · pointer: \(m.pointerNote?.0 ?? "-") · asked: \(asked)")
  check("list read again, with it", wait(60) { m.listState == .ok && m.list.contains { $0.id == p.id } })
  s.reload()
  let saved = (s.original["mcpServers"] as? [String: Any])?[p.id]
  check("config: mcpServers.\(p.id) saved", saved != nil)
  print("  config: \(json(saved))")
  let card = m.cards().first { $0.id == p.id }
  print("  card: \(card?.statuses.map(\.label) ?? []) guide=\(card?.guide ?? false) pointerMissing=\(m.pointerMissing) keys=\(m.keys.sorted())")
  print("  keys refused: \(m.keyFailed[p.id]?.sorted() ?? [])")
  check("keys: each in .env (by name; no value is read), or refused and shown as 키 필요",
    secrets.allSatisfy { k in m.keys.contains(k.0) || (m.keyFailed[p.id]?.contains(k.0) == true && card?.statuses.contains(.needsKey) == true) })
  if p.hasGuideFile {
    let agents = String(decoding: FileManager.default.contents(atPath: DocFile.find("rules").path) ?? Data(), as: UTF8.self)
    check(
      lineBefore ? "답변 규칙: its line already in, nothing offered" : "답변 규칙: its line in, offered once (answered yes)",
      agents.contains(ToolRules.guideLine) && asked.filter { $0 == ToolRules.guideQuestion }.count == (lineBefore ? 0 : 1))
  }

  // 편집
  let edits = pairs("--edit-set")
  if let card, !edits.isEmpty {
    asked = []
    m.edit(card)
    check("편집: the installed copy inspected, the form filled", wait(60) { m.flow?.step != .inspecting } && m.flow?.step == .form)
    print("  values \(m.flow?.values ?? [:]) · keys saved \(m.flow?.secretsSaved.sorted() ?? []) · problems \(m.flow?.problems ?? [])")
    for (k, v) in edits { m.set(k, v) }
    m.probe()
    _ = wait(150) { m.flow?.probe != .running }
    print("  block: \(m.flow?.block ?? "none")")
    m.install()
    check("편집: saved", wait(240) { m.flow == nil || m.flow?.step == .form } && m.flow == nil)
    if let f = m.flow { print("  errors \(f.errors)") }
    s.reload()
    let after = (s.original["mcpServers"] as? [String: Any])?[p.id] as? [String: Any]
    print("  config args: \(json(after?["args"])) · asked: \(asked)")
    let shown = ((after?["args"] as? [String]) ?? []) + ((after?["env"] as? [String: String]) ?? [:]).values
    check("편집: the config has the new settings", edits.allSatisfy { shown.contains($0.1) })
  }

  // 빼기
  if let card = m.cards().first(where: { $0.id == p.id }) {
    m.remove(card)
    check("빼기: done", wait(120) { m.removing == nil && m.note != nil })
    _ = wait(60) { m.listState == .ok && !m.list.contains { $0.id == p.id } }
    s.reload()
    check("빼기: out of the config and the list, its files and guide gone",
      (s.original["mcpServers"] as? [String: Any])?[p.id] == nil && !m.list.contains { $0.id == p.id }
        && !FileManager.default.fileExists(atPath: AppPaths.dataRoot + "/tools/" + p.id)
        && !FileManager.default.fileExists(atPath: ToolRules.guideFile(dataRoot: AppPaths.dataRoot, id: p.id)))
    print("  note: \(m.note?.0 ?? "-")")
  }
  return ok
}

/// The sheet at a step, from ToolsFake's replies (the same ones the selftest checks).
@MainActor
func toolsSnapshotFlow(_ step: String) -> ToolFlow {
  var f = ToolFlow(mode: .add, source: ToolsFake.path)
  guard case .ok(let pkg, let warnings) = ToolRules.inspect(ToolsFake.inspect), case .ok(let tools, _) = ToolRules.probe(ToolsFake.probe) else { return f }
  switch step {
  case "inspecting": return f
  case "failed":
    f.step = .failed
    f.errors = ["slackme-tool.json의 command가 패키지 밖을 가리켜요 (FAKE)", "bin/fake-chain이 실행 파일이 아니에요 (FAKE)"]
    return f
  case "command":
    f = ToolFlow(mode: .command, source: "")
    f.cmdPath = "/opt/FAKE/bin/fake-mcp"
    f.cmdId = "fake-mcp"
    f.cmdArgs = "--port\n7000"
    f.cmdRead = "search, read_page"
    return f
  case "problems":
    f.load(pkg, problems: ["bin/fake-chain: 실행 파일이 아니에요 (FAKE)", "secrets: 읽기 도구(tools.read)가 있는 패키지는 비밀값을 받을 수 없어요 (FAKE)"], current: nil, saved: [])
    return f
  case "probed-read":
    var p = pkg
    p.secrets = []
    p.read = ["chain_info", "get_balance"]
    p.approval = ["send_tx"]
    f.load(p, problems: [], current: nil, saved: [])
    f.trust = true
    f.values = ["rpcUrl": "https://rpc.fake.invalid"]
    f.tools = tools
    f.choices = ToolRules.choices(tools, p, current: nil, keep: [:])
    f.probe = .done
    f.probedWith = f.sets
    return f
  case "edit":
    f = ToolFlow(mode: .edit("fake-chain"), source: "/tmp/FAKE/data/tools/fake-chain")
    var p = pkg
    p.installed = true
    p.quarantined = false
    f.load(p, problems: [], current: ToolRules.server("fake-chain", ToolsFake.server), saved: ["FAKE_CHAIN_KEY_FILE"])
    return f
  default: break
  }
  f.load(pkg, problems: warnings, current: nil, saved: [])
  f.guide = "# Fake Chain (FAKE)\n가짜 체인을 읽는 도구예요. RPC 주소를 넣고, 보낼 때 쓰는 키 파일을 골라요.\n- chain_info: 체인 상태\n- send_tx: 전송 (✅ 뒤에만)"
  if step == "probed" || step == "installing" {
    f.trust = true
    f.values = ["rpcUrl": "https://rpc.fake.invalid", "accounts": "acct-fake-1\nacct-fake-2"]
    f.tools = tools
    f.choices = ToolRules.choices(tools, pkg, current: nil, keep: [:])
    f.choices["chain_info"] = .off
    f.probe = .done
    f.probedWith = f.sets
    f.secretValues = ["FAKE_CHAIN_KEY_FILE": "/tmp/FAKE/keys/chain.key"]
    if step == "installing" { f.step = .installing }
  }
  return f
}
#endif
