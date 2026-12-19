// 시작하기's building blocks (Setup.swift draws the page with them, in SetupInk's tokens; the 처음 설정 가이드,
// Onboarding.swift, too): the steps' progress strip, a numbered step on a rail, the 10 pt card, a titled group inside a
// step, a callout, the one filled button, and text that sets its commands and paths in monospace. Where the page stands
// is read from the setup model's own state (SetupSteps, pure, --selftest): nothing here changes what the page does.

import AppKit
import SwiftUI

// MARK: - Where the page stands (pure, --selftest)

/// The page's steps, in order. Without `onboard` there is no Claude에게 맡기기.
enum SetupStage: Equatable {
  case ready, assist, review, connect, start
  var title: String {
    switch self {
    case .ready: return "준비"
    case .assist: return "Claude에게 맡기기"
    case .review: return "확인"
    case .connect: return "Claude 연결"
    case .start: return "시작"
    }
  }
}

/// How far a step has got.
enum SetupStageState: Equatable {
  /// Not yet.
  case open
  /// Not yet, and what 시작 needs is stuck (a failed login, a failed 시작): it holds the place until fixed.
  case blocked
  /// Over.
  case done
  /// Over without being done (직접 입력할게요 instead of Claude에게 맡기기).
  case skipped
  /// Over, but it did not go well (Claude Code missing or logged out, Claude found nothing): the page goes on to the
  /// next step, the mark asks for a look.
  case failed
}

/// What a step shows in the strip and on its badge.
enum SetupMark: Equatable { case done, skipped, current, upcoming, attention }

enum SetupSteps {
  /// The first step not over is the current one (a stuck one asks for a look there); a step that did not go well asks
  /// for a look without holding the place.
  static func marks(_ states: [SetupStageState]) -> [SetupMark] {
    let current = states.firstIndex { $0 == .open || $0 == .blocked }
    return states.enumerated().map { i, st in
      switch st {
      case .done: return .done
      case .skipped: return .skipped
      case .failed, .blocked: return .attention
      case .open: return i == current ? .current : .upcoming
      }
    }
  }

  /// 준비: the owner's Claude Code as the bot's status says (nil: not answered yet), else the older checks (Claude Code
  /// by its version, what runs the bot), as the card shows them. A problem there does not keep 시작 off: the page goes on.
  static func ready(status: OnboardStatus?, waiting: Bool, claude: SetupCheck?, bot: SetupCheck?) -> SetupStageState {
    if let st = status { return SetupAssist.claudeLine(st).level == .ok ? .done : .failed }
    if waiting { return .open }
    guard let claude, let bot else { return .open }
    return claude.ok && bot.ok ? .done : .failed
  }

  static func assist(_ phase: DiscoverPhase, manual: Bool) -> SetupStageState {
    switch phase {
    case .done: return .done
    case .failed: return .failed
    case .running: return .open
    case .idle: return manual ? .skipped : .open
    }
  }

  /// 확인: the form is there and has what 시작 needs from it (a name, a member id in shape).
  static func review(formShown: Bool, name: String, slackId: String) -> SetupStageState {
    formShown && SetupAssist.startBlocker(name: name, slackId: slackId, connected: true) == nil ? .done : .open
  }

  static func connect(connected: Bool, problem: Bool) -> SetupStageState { connected ? .done : problem ? .blocked : .open }
}

extension SetupModel {
  /// The steps on the page and how far each has got (시작 stays open, or asks for a look after a failed 시작: the page
  /// goes away once it is over).
  var stages: [(stage: SetupStage, state: SetupStageState)] {
    let st = link.status
    let ready = SetupSteps.ready(
      status: st, waiting: st == nil && link.state == .unknown && assistAvailable, claude: claude, bot: st == nil ? node : SetupCheck(ok: true, value: ""))
    let loginFailed = link.loginNote.map { $0.1 == .bad } ?? false
    var out: [(SetupStage, SetupStageState)] = [(.ready, ready)]
    if showAssist { out.append((.assist, SetupSteps.assist(phase, manual: manual))) }
    out.append((.review, SetupSteps.review(formShown: formShown, name: name, slackId: slackId)))
    out.append((.connect, SetupSteps.connect(connected: connected, problem: loginFailed && !link.loggingIn)))
    out.append((.start, error == nil ? .open : .blocked))
    return out
  }
}

// MARK: - The strip

/// One stop on the strip: its name, its badge, whether it is the step in hand, whether the hairline after it is lit,
/// and (the guide's) what a click does.
struct SetupStop {
  let title: String
  /// nil: an arrow (시작).
  var number: Int?
  let mark: SetupMark
  /// The step in hand: its name in the strong ink, and a second ring when its badge says something else (done, …).
  var here = false
  /// The hairline after it takes the accent.
  var lit = false
  var help = ""
  /// Clickable (the guide: go to that step); nil: a plain stop.
  var action: (() -> Void)? = nil
}

/// The steps in one slim line under the title: a dot each (✓ done, – skipped, ! to look at, the number otherwise) and
/// its name, joined by hairlines that take the accent as the steps go by.
struct SetupProgress: View {
  @Environment(\.palette) var p
  @Environment(\.ink) var ink
  let stops: [SetupStop]

  init(stops: [SetupStop]) { self.stops = stops }

  /// 시작하기's steps: numbered, 시작 an arrow; the step in hand is the current one, a hairline is lit once the step
  /// before it is over.
  init(steps: [(stage: SetupStage, mark: SetupMark)]) {
    stops = steps.enumerated().map { i, st in
      SetupStop(
        title: st.stage.title, number: st.stage == .start ? nil : i + 1, mark: st.mark, here: st.mark == .current,
        lit: [SetupMark.done, .skipped].contains(st.mark))
    }
  }

  var body: some View {
    HStack(spacing: 8) {
      ForEach(Array(stops.enumerated()), id: \.offset) { i, st in
        if i > 0 {
          Rectangle().fill(stops[i - 1].lit ? ink.accent.opacity(0.45) : p.surfaceBorder).frame(height: 1).frame(minWidth: 14, maxWidth: .infinity)
        }
        SetupStopView(stop: st)
      }
    }
  }
}

private struct SetupStopView: View {
  @Environment(\.palette) var p
  @Environment(\.ink) var ink
  let stop: SetupStop
  @State private var hover = false

  var body: some View {
    if let action = stop.action {
      Button(action: action) { label.contentShape(Rectangle().inset(by: -7)) }
        .buttonStyle(PressStyle())
        .onHover { hover = $0 }
        .help(stop.help)
    } else {
      label
    }
  }

  var label: some View {
    HStack(spacing: 7) {
      SetupBadge(number: stop.number, mark: stop.mark, size: 18, here: stop.here && stop.mark != .current)
      Text(stop.title).font(stop.here ? TS.captionMedium : TS.caption)
        .foregroundStyle(stop.here ? ink.strong : hover ? p.fg : stop.mark == .upcoming ? p.faint : p.mutedFg)
        .fixedSize()
    }
  }
}

/// A step's number in a circle: filled with the accent once done, ringed in it while current, a dash when skipped, ! to
/// look at; 시작 (no number) is an arrow.
struct SetupBadge: View {
  @Environment(\.palette) var p
  @Environment(\.ink) var ink
  let number: Int?
  let mark: SetupMark
  var size: CGFloat = 24
  /// A second, outer ring in the accent: the step in hand when its mark is not .current (the guide's strip).
  var here = false
  var body: some View {
    let glyph = size * 0.42
    ZStack {
      switch mark {
      case .done:
        Circle().fill(ink.accent)
        Image(systemName: "checkmark").font(.system(size: glyph, weight: .bold)).foregroundStyle(ink.onAccent)
      case .skipped:
        Circle().fill(p.surface).overlay(Circle().strokeBorder(p.surfaceBorder, lineWidth: 1))
        Image(systemName: "minus").font(.system(size: glyph, weight: .bold)).foregroundStyle(p.mutedFg)
      case .attention:
        Circle().fill(ink.warnSoft).overlay(Circle().strokeBorder(p.warning.opacity(0.8), lineWidth: 1.2))
        Image(systemName: "exclamationmark").font(.system(size: glyph, weight: .bold)).foregroundStyle(p.warning)
      case .current:
        Circle().fill(ink.accentSoft).overlay(Circle().strokeBorder(ink.accent, lineWidth: 1.4))
        label(ink.accent)
      case .upcoming:
        Circle().fill(p.surface).overlay(Circle().strokeBorder(p.surfaceBorder, lineWidth: 1))
        label(p.faint)
      }
    }
    .frame(width: size, height: size)
    .overlay {
      if here { Circle().strokeBorder(ink.accent.opacity(0.7), lineWidth: 1.2).padding(-3.5) }
    }
  }

  @ViewBuilder func label(_ c: Color) -> some View {
    if let number {
      Text("\(number)").font(.system(size: size * 0.46, weight: .semibold, design: .monospaced)).foregroundStyle(c)
    } else {
      Image(systemName: "arrow.right").font(.system(size: size * 0.42, weight: .bold)).foregroundStyle(c)
    }
  }
}

// MARK: - A step

/// The steps' measures: the gutter the badges and the rail sit in, the space between steps, a badge.
enum SetupMetrics {
  static let gutter: CGFloat = 38
  static let gap: CGFloat = 34
  static let badge: CGFloat = 24
}

/// One step: its badge in the gutter, its title and a line about it, an action on the right; what it holds below, in
/// line with the title. A hairline rail joins the badge to the next step's (in the accent once this one is over).
struct SetupStep<Trailing: View, Content: View>: View {
  @Environment(\.palette) var p
  @Environment(\.ink) var ink
  let number: Int
  let title: String
  let about: String
  let mark: SetupMark
  /// The space down to the next step (the rail crosses it); nil: no rail.
  var railGap: CGFloat? = SetupMetrics.gap
  @ViewBuilder var trailing: Trailing
  @ViewBuilder var content: Content

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(alignment: .center, spacing: 0) {
        SetupBadge(number: number, mark: mark, size: SetupMetrics.badge).frame(width: SetupMetrics.gutter, alignment: .leading)
        HStack(alignment: .firstTextBaseline, spacing: 10) {
          Text(title).font(SetupType.step).foregroundStyle(mark == .upcoming ? p.mutedFg : ink.strong).fixedSize()
          Text(about).font(TS.caption).foregroundStyle(p.mutedFg).lineLimit(1).truncationMode(.tail)
        }
        Spacer(minLength: 12)
        trailing
      }
      content.padding(.leading, SetupMetrics.gutter)
    }
    .background(alignment: .topLeading) {
      if let railGap {
        Rectangle().fill([SetupMark.done, .skipped].contains(mark) ? ink.accent.opacity(0.4) : p.surfaceBorder)
          .frame(width: 1)
          .padding(.top, SetupMetrics.badge + 6).padding(.bottom, -(railGap - 6))
          .padding(.leading, SetupMetrics.badge / 2 - 0.5)
      }
    }
  }
}

extension SetupStep where Trailing == EmptyView {
  init(number: Int, title: String, about: String, mark: SetupMark, railGap: CGFloat? = SetupMetrics.gap, @ViewBuilder content: () -> Content) {
    self.init(number: number, title: title, about: about, mark: mark, railGap: railGap, trailing: { EmptyView() }, content: content)
  }
}

// MARK: - Cards, groups, callouts

/// The page's card: the surface, 10 pt corners, a hairline border (the accent's, faintly, to mark the step in hand).
struct SetupCard<C: View>: View {
  @Environment(\.palette) var p
  @Environment(\.ink) var ink
  var highlight = false
  @ViewBuilder var content: C
  var body: some View {
    content
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(p.surface, in: RoundedRectangle(cornerRadius: 10))
      .clipShape(RoundedRectangle(cornerRadius: 10))
      .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(highlight ? ink.accent.opacity(0.45) : p.surfaceBorder, lineWidth: 1))
  }
}

/// A part of 확인 (나, 지켜볼 채널, 코드 레포, 원격 Rex, 설정 프리셋): a 13 pt title and a line about it, then its card of
/// rows split by hairlines.
struct SetupGroup<C: View>: View {
  @Environment(\.palette) var p
  @Environment(\.ink) var ink
  let title: String
  let about: String
  @ViewBuilder var rows: C
  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Text(title).font(SetupType.group).foregroundStyle(ink.strong).fixedSize()
        Text(about).font(TS.caption).foregroundStyle(p.mutedFg).fixedSize(horizontal: false, vertical: true)
      }
      SetupCard { VStack(spacing: 0) { rows } }
    }
  }
}

/// A card's quiet last row (the privacy line, the connector line): a slightly sunken band under a hairline.
struct SetupCardFoot<C: View>: View {
  @Environment(\.palette) var p
  @ViewBuilder var content: C
  var body: some View {
    VStack(spacing: 0) {
      Hairline()
      HStack(spacing: 8) { content }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16).padding(.vertical, 9)
        .background(p.canvas.opacity(0.7))
    }
  }
}

/// Something to look at (a warning) or that failed: an icon, the words (and what to do, in a second line), an action on
/// the right; on a wash of its colour, never a shout.
struct SetupCallout<Trailing: View>: View {
  enum Tone { case warn, bad }
  @Environment(\.palette) var p
  @Environment(\.ink) var ink
  let tone: Tone
  let text: String
  var hint: String? = nil
  @ViewBuilder var trailing: Trailing
  var body: some View {
    let c = tone == .bad ? p.destructive : p.warning
    HStack(alignment: .center, spacing: 10) {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Image(systemName: tone == .bad ? "xmark.octagon" : "exclamationmark.triangle").font(.system(size: 12, weight: .medium)).foregroundStyle(c)
        VStack(alignment: .leading, spacing: 2) {
          CodeText(text: text, font: TS.label, color: tone == .bad ? c : p.fg)
          if let hint, !hint.isEmpty { CodeText(text: hint) }
        }
      }
      Spacer(minLength: 8)
      trailing
    }
    .padding(.horizontal, 12).padding(.vertical, 9)
    .background(tone == .bad ? ink.badSoft : ink.warnSoft, in: RoundedRectangle(cornerRadius: 8))
    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(c.opacity(0.22), lineWidth: 1))
  }
}

extension SetupCallout where Trailing == EmptyView {
  init(tone: Tone, text: String, hint: String? = nil) {
    self.init(tone: tone, text: text, hint: hint, trailing: { EmptyView() })
  }
}

// MARK: - Controls and text

/// 선택, beside what can be left out: a small outlined tag.
struct OptionalTag: View {
  @Environment(\.palette) var p
  var body: some View {
    Text("선택").font(.system(size: 10.5, weight: .medium)).foregroundStyle(p.faint)
      .padding(.horizontal, 5).padding(.vertical, 1)
      .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(p.surfaceBorder, lineWidth: 1))
  }
}

/// The page's one filled button (Claude에게 맡기기, 시작): the accent with its own ink; off, a quiet sunken one.
struct AccentButton: View {
  @Environment(\.palette) var p
  @Environment(\.ink) var ink
  let text: String
  var icon: String? = nil
  var disabled = false
  var minWidth: CGFloat = 0
  let action: () -> Void
  @State private var hover = false
  var body: some View {
    Button(action: action) {
      HStack(spacing: 6) {
        if let icon { Image(systemName: icon).font(.system(size: 11, weight: .semibold)) }
        Text(text).font(.system(size: 13, weight: .semibold))
      }
      .foregroundStyle(disabled ? p.faint : ink.onAccent)
      .padding(.horizontal, 16).frame(minWidth: minWidth).frame(height: 32)
      .background(disabled ? p.muted : ink.accent.opacity(hover ? 0.88 : 1), in: RoundedRectangle(cornerRadius: 7))
      .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(disabled ? p.surfaceBorder : .clear, lineWidth: 1))
      .contentShape(Rectangle())
    }
    .buttonStyle(PressStyle())
    .disabled(disabled)
    .onHover { hover = $0 }
  }
}

/// A line whose commands, paths, files and addresses read as code: `claude setup-token`, `gh auth login`, `~/…`, `.env`,
/// `config/….json`, https://…, the guide's `AGENTS.md`, `knowledge/hub`, `state/docs` and Claude Code's hook events; the
/// rest as given. Every word stays as written (only the type changes).
struct CodeText: View {
  @Environment(\.palette) var p
  let text: String
  var font: Font = TS.caption
  var color: Color? = nil
  var body: some View {
    Text(CodeText.attributed(text, code: p.fg)).font(font).foregroundStyle(color ?? p.mutedFg).fixedSize(horizontal: false, vertical: true)
  }

  private static let pattern = try? NSRegularExpression(
    pattern: #"claude setup-token|claude --version|gh auth login|\bclaude(?=[를을이가는도])|(?<![\w/.:~])~?/[A-Za-z.][^·,()\n\p{script=Hangul}]*?(?=\s+·|\s*$|[,()]|\s*\p{script=Hangul})|\.env(?![A-Za-z0-9_])|config/[A-Za-z0-9._-]+\.json|https?://[^\s·,()\p{script=Hangul}]+|(?<![A-Za-z0-9_./-])(?:AGENTS\.md|knowledge/hub|state/docs|SessionStart|SessionEnd|PreCompact)(?![A-Za-z0-9_/])"#)

  /// The parts read as code (pure, --selftest).
  static func spans(_ s: String) -> [String] {
    guard let re = pattern else { return [] }
    return re.matches(in: s, range: NSRange(s.startIndex..., in: s)).compactMap { Swift.Range($0.range, in: s).map { String(s[$0]) } }
  }

  static func attributed(_ s: String, code: Color) -> AttributedString {
    var out = AttributedString(s)
    guard let re = pattern else { return out }
    for m in re.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
      guard let r = Swift.Range(m.range, in: s), let lo = AttributedString.Index(r.lowerBound, within: out),
        let hi = AttributedString.Index(r.upperBound, within: out)
      else { continue }
      out[lo..<hi].font = SetupType.mono
      out[lo..<hi].foregroundColor = code
    }
    return out
  }
}

#if SLACKME_SELFTEST
// MARK: - Selftest

/// Where the page stands, and what reads as code (`--selftest`). Made-up paths only.
func setupStepsSelftest(_ check: (String, Bool) -> Void) {
  check("setup steps: the first step not over is current, the rest upcoming; what is over keeps its mark",
    SetupSteps.marks([.done, .skipped, .open, .open, .open]) == [.done, .skipped, .current, .upcoming, .upcoming]
      && SetupSteps.marks([.done, .done, .done, .done, .open]) == [.done, .done, .done, .done, .current])
  check("setup steps: what 시작 needs, stuck, asks for a look and holds the place; a step that did not go well asks but the page goes on",
    SetupSteps.marks([.done, .done, .done, .blocked, .open]) == [.done, .done, .done, .attention, .upcoming]
      && SetupSteps.marks([.done, .failed, .open, .done, .open]) == [.done, .attention, .current, .done, .upcoming]
      && SetupSteps.marks([.failed, .done, .done, .done, .open]) == [.attention, .done, .done, .done, .current])
  var ready = OnboardStatus()
  ready.claudePath = "/home/o/.local/bin/claude"
  ready.userLoggedIn = true
  var loggedOut = ready
  loggedOut.userLoggedIn = false
  let ok = SetupCheck(ok: true, value: "v"), bad = SetupCheck(ok: false, value: "찾지 못함")
  check("setup steps: 준비 by the status (ready, logged out), waiting for it, else by the older checks",
    SetupSteps.ready(status: ready, waiting: false, claude: nil, bot: nil) == .done
      && SetupSteps.ready(status: loggedOut, waiting: false, claude: ok, bot: ok) == .failed
      && SetupSteps.ready(status: nil, waiting: true, claude: ok, bot: ok) == .open
      && SetupSteps.ready(status: nil, waiting: false, claude: ok, bot: ok) == .done
      && SetupSteps.ready(status: nil, waiting: false, claude: ok, bot: bad) == .failed
      && SetupSteps.ready(status: nil, waiting: false, claude: nil, bot: nil) == .open)
  check("setup steps: Claude에게 맡기기 done, failed, running, skipped by 직접 입력할게요",
    SetupSteps.assist(.done("x"), manual: false) == .done && SetupSteps.assist(.failed("x"), manual: false) == .failed
      && SetupSteps.assist(.running(since: Date()), manual: true) == .open && SetupSteps.assist(.idle, manual: true) == .skipped
      && SetupSteps.assist(.idle, manual: false) == .open)
  check("setup steps: 확인 once the form has a name and a member id in shape; Claude 연결 by the bot's Claude",
    SetupSteps.review(formShown: true, name: "홍길동", slackId: "u0fakeuser1") == .done
      && SetupSteps.review(formShown: false, name: "홍길동", slackId: "U0FAKEUSER1") == .open
      && SetupSteps.review(formShown: true, name: "홍길동", slackId: "C0FAKECHAN1") == .open
      && SetupSteps.connect(connected: true, problem: true) == .done && SetupSteps.connect(connected: false, problem: true) == .blocked)
  check("code text: commands, paths, files and addresses, never the words around them",
    CodeText.spans("터미널에서 claude setup-token을 실행하고 나온 토큰을 붙여 넣어요. 이 맥의 .env에만 저장해요") == ["claude setup-token", ".env"]
      && CodeText.spans("owner@example.com · ~/.local/bin/claude") == ["~/.local/bin/claude"]
      && CodeText.spans("최근 커밋 · ~/code/My Projects/fake-api") == ["~/code/My Projects/fake-api"]
      && CodeText.spans("~/My Code/x/slackme-bot · 터미널에서 claude --version으로 확인해 주세요") == ["~/My Code/x/slackme-bot", "claude --version"]
      && CodeText.spans("터미널에서 claude를 한 번 실행해 로그인해 주세요 · Claude Code와 claude.ai는 그대로") == ["claude"]
      && CodeText.spans("터미널에서 gh auth login을 실행하면 /opt/homebrew/bin/gh로 레포를 더 찾아요") == ["gh auth login", "/opt/homebrew/bin/gh"]
      && CodeText.spans("config/bot-launch.json의 bin을 확인해 주세요 · https://github.com/조직/레포") == ["config/bot-launch.json", "https://github.com/"]
      && CodeText.spans("질문·결정은 부르면 답해요가 켜진 채널에서만 돼요").isEmpty)
  check("code text: the guide's files, folders and hook events, never the words around them",
    CodeText.spans("~/.claude/settings.json에 봇의 항목만 넣어요 (SessionEnd·PreCompact)") == ["~/.claude/settings.json", "SessionEnd", "PreCompact"]
      && CodeText.spans("답변 모델이 봇이 정리한 사본(knowledge/hub)을 찾도록 AGENTS.md에 한 줄을 넣어요") == ["knowledge/hub", "AGENTS.md"]
      && CodeText.spans("원본은 이 맥의 state/docs에만 남고, 세션을 시작하면(SessionStart) 알려 줘요") == ["state/docs", "SessionStart"]
      && CodeText.spans("SessionEnd와 PreCompact는 맥의state/docs에") == ["SessionEnd", "PreCompact", "state/docs"]
      && CodeText.spans("Sessions and SessionStarter, my-knowledge/hub, knowledge/hubs, knowledge/hub/INDEX.md, xAGENTS.md").isEmpty)
}
#endif
