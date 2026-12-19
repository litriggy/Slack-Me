// Design tokens and building blocks: a neutral grey palette, a blue chart ramp, 8 pt cards, a 6/4 pt segmented pill, an
// 11-12-13-14-36 type ladder. Restraint rules: numbers in ink, colour only where the owner must act, outline glyphs in
// muted ink, no emoji.
// Everything is drawn from Text/shapes/Button so it renders the same live and under ImageRenderer (--snapshot).

import AppKit
import SwiftUI

func hex(_ v: UInt32, _ a: Double = 1) -> Color {
  Color(.sRGB, red: Double((v >> 16) & 0xff) / 255, green: Double((v >> 8) & 0xff) / 255, blue: Double(v & 0xff) / 255, opacity: a)
}

struct Palette {
  let canvas, surface, fg, mutedFg, faint, muted, hover, surfaceBorder, border, sidebar, sidebarAccent, primary: Color
  let success, warning, destructive, brand: Color
  let chart: [Color]  // chart1 (strongest, the base of a stack) … chart5
  /// The window behind the rail and the card.
  let appShell: Color

  static let light = Palette(
    canvas: hex(0xfbfbfb), surface: hex(0xffffff), fg: hex(0x09090b), mutedFg: hex(0x64636e), faint: hex(0x81818b), muted: hex(0xf4f4f5),
    hover: hex(0xf4f4f5), surfaceBorder: hex(0xe4e4e7), border: hex(0xececef), sidebar: hex(0xf3f3f4), sidebarAccent: hex(0xe9e9eb),
    primary: hex(0x18181b), success: hex(0x1c882d), warning: hex(0xb98a00), destructive: hex(0xe7000b), brand: hex(0x0070e3),
    chart: [0x2171cc, 0x5894e0, 0x85b4f0, 0xb4d0f5, 0xd8e6f9].map { hex($0) }, appShell: hex(0xf3f3f4))
  static let dark = Palette(
    canvas: hex(0x101013), surface: hex(0x17171a), fg: hex(0xfafafa), mutedFg: hex(0x9f9fa9), faint: hex(0x7f7f89), muted: hex(0x2a2a2d),
    hover: hex(0x2a2a2d), surfaceBorder: Color.white.opacity(0.09), border: Color.white.opacity(0.06), sidebar: hex(0x17171a),
    sidebarAccent: hex(0x2a2a2d), primary: hex(0xe4e4e7), success: hex(0x4aa651), warning: hex(0xcb9400), destructive: hex(0xff6467),
    brand: hex(0x4390ee), chart: [0x59a6ff, 0x4c88d3, 0x3f6aa1, 0x364e6d, 0x293442].map { hex($0) }, appShell: hex(0x0a0a0d))

  /// The single status word (sidebar "상태 · 정상", popover header): the one place green is used.
  func level(_ l: Level) -> Color {
    switch l {
    case .ok: return success
    case .warn: return warning
    case .bad: return destructive
    case .neutral: return faint
    }
  }
  /// Everywhere else: colour only when the owner must act; healthy and neutral stay ink/muted.
  func attention(_ l: Level) -> Color? { l == .bad ? destructive : l == .warn ? warning : nil }
}

/// The type ladder: 11 to 14 pt for text, 36 pt for KPI values. Hangul is set without tracking.
enum TS {
  static let micro = Font.system(size: 11, weight: .medium)  // KPI label
  static let caption = Font.system(size: 12)  // meta, sub-lines, axis
  static let captionMedium = Font.system(size: 12, weight: .medium)  // segmented, column headers, section headers
  static let label = Font.system(size: 13)  // activity rows
  static let labelMedium = Font.system(size: 13, weight: .medium)
  static let body = Font.system(size: 14)  // sidebar, table names, tabs
  static let bodyMedium = Font.system(size: 14, weight: .medium)
  static let title = Font.system(size: 14, weight: .semibold)  // card titles
  static let display = Font.system(size: 36, weight: .semibold).monospacedDigit()  // KPI value
  static let displayUnit = Font.system(size: 15, weight: .medium)  // a unit (분, 초) next to a KPI value
}

private struct PaletteKey: EnvironmentKey { static let defaultValue = Palette.light }
extension EnvironmentValues {
  var palette: Palette {
    get { self[PaletteKey.self] }
    set { self[PaletteKey.self] = newValue }
  }
}

/// Picks the token set from the color scheme (works the same live and offscreen).
struct Themed<C: View>: View {
  @Environment(\.colorScheme) var scheme
  @ViewBuilder var content: C
  var body: some View { content.environment(\.palette, scheme == .dark ? .dark : .light) }
}

/// Pressed feedback for every drawn control: 0.96 (never below 0.95). Offscreen it is simply not pressed.
struct PressStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .scaleEffect(configuration.isPressed ? 0.96 : 1)
      .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
  }
}

/// A card: surface fill, 8 pt corners, a 1 pt border.
struct Card<C: View>: View {
  @Environment(\.palette) var p
  @ViewBuilder var content: C
  var body: some View {
    content
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(p.surface, in: RoundedRectangle(cornerRadius: 8))
      .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(p.surfaceBorder, lineWidth: 1))
  }
}

/// Card header: a 14 pt semibold title, optional faint count, optional trailing slot.
struct CardHeader<T: View>: View {
  @Environment(\.palette) var p
  let title: String
  var count: String? = nil
  @ViewBuilder var trailing: T
  var body: some View {
    HStack(spacing: 8) {
      Text(title).font(TS.title).foregroundStyle(p.fg)
      if let count { Text(count).font(.system(size: 12).monospacedDigit()).foregroundStyle(p.faint) }
      Spacer(minLength: 12)
      trailing
    }
  }
}
extension CardHeader where T == EmptyView {
  init(title: String, count: String? = nil) {
    self.title = title
    self.count = count
    self.trailing = EmptyView()
  }
}

/// Card-scoped segmented pill: a muted track (6 pt corners, 2 pt inset), every segment 12 pt medium, the chosen one a
/// raised surface pill (4 pt corners). Callers never draw it with fewer than two options.
struct Seg<T: Hashable>: View {
  @Environment(\.palette) var p
  let items: [(T, String)]
  @Binding var selection: T
  @State private var hovered: T?
  var body: some View {
    HStack(spacing: 2) {
      ForEach(Array(items.enumerated()), id: \.offset) { _, it in
        let on = it.0 == selection
        Button {
          selection = it.0
        } label: {
          Text(it.1).font(TS.captionMedium)
            .foregroundStyle(on || hovered == it.0 ? p.fg : p.mutedFg)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background {
              if on {
                RoundedRectangle(cornerRadius: 4).fill(p.surface)
                  .shadow(color: Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.07), radius: 1, y: 1)
              }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
        .onHover { hovered = $0 ? it.0 : (hovered == it.0 ? nil : hovered) }
      }
    }
    .padding(2)
    .background(p.muted, in: RoundedRectangle(cornerRadius: 6))
  }
}

/// A KPI value: digits in display size, Hangul/Latin units small and muted ("2분 40초" → 2 분 40 초).
struct ValueText: View {
  @Environment(\.palette) var p
  let parts: [(String, String)]
  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 3) {
      ForEach(Array(parts.enumerated()), id: \.offset) { i, part in
        Text(part.0).font(TS.display).kerning(-0.6).foregroundStyle(p.fg)
        if !part.1.isEmpty { Text(part.1).font(TS.displayUnit).foregroundStyle(p.mutedFg).padding(.trailing, i < parts.count - 1 ? 5 : 0) }
      }
    }
    .lineLimit(1)
  }
}

/// One cell of the KPI strip: 20 pt padding, 8 pt between a micro label, the display value and a caption hint.
struct KPI: View {
  @Environment(\.palette) var p
  let label: String
  let value: [(String, String)]
  let sub: String
  var help: String? = nil
  init(label: String, value: String, sub: String, help: String? = nil) {
    self.label = label
    self.value = [(value, "")]
    self.sub = sub
    self.help = help
  }
  init(label: String, parts: [(String, String)], sub: String, help: String? = nil) {
    self.label = label
    self.value = parts
    self.sub = sub
    self.help = help
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(label).font(TS.micro).foregroundStyle(p.mutedFg).lineLimit(1)
      ValueText(parts: value)
      Text(sub).font(TS.caption).foregroundStyle(p.mutedFg).lineLimit(1).truncationMode(.tail)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(20)
    .help(help ?? "")
  }
}

/// Sidebar row: 32 pt tall, 12 pt side padding, 10 pt gap, 14 pt text; muted until hovered or selected; counts faint.
struct SideItem: View {
  @Environment(\.palette) var p
  let icon: String
  let label: String
  var trailing: String = ""
  var trailingColor: Color? = nil
  var selected = false
  var action: () -> Void = {}
  @State private var hover = false
  var body: some View {
    Button(action: action) {
      HStack(spacing: 10) {
        Image(systemName: icon).font(.system(size: 14)).frame(width: 16).foregroundStyle(selected || hover ? p.fg : p.mutedFg)
        Text(label).font(TS.body).foregroundStyle(selected || hover ? p.fg : p.mutedFg)
        Spacer(minLength: 6)
        if !trailing.isEmpty {
          Text(trailing).font(.system(size: 12).monospacedDigit()).foregroundStyle(trailingColor ?? p.faint).lineLimit(1)
        }
      }
      .padding(.horizontal, 12).frame(height: 32)
      .background(selected ? p.sidebarAccent : hover ? p.sidebarAccent.opacity(0.6) : .clear, in: RoundedRectangle(cornerRadius: 8))
      .contentShape(Rectangle())
    }
    .buttonStyle(PressStyle())
    .onHover { hover = $0 }
  }
}

/// Header tab: 14 pt medium, muted → ink on hover/active, a 2 pt ink line under the active one.
/// Drawn only when a page has two or more tabs.
struct TabText: View {
  @Environment(\.palette) var p
  let text: String
  let active: Bool
  var action: () -> Void = {}
  @State private var hover = false
  var body: some View {
    Button(action: action) {
      VStack(spacing: 0) {
        Spacer(minLength: 0)
        Text(text).font(TS.bodyMedium).foregroundStyle(active || hover ? p.fg : p.mutedFg).padding(.horizontal, 10)
        Spacer(minLength: 0)
        Rectangle().fill(active ? p.fg : .clear).frame(height: 2)
      }
      .fixedSize(horizontal: true, vertical: false)
      .contentShape(Rectangle())
    }
    .buttonStyle(PressStyle())
    .onHover { hover = $0 }
  }
}

/// Page-scoped filter = an outline button with a menu (pills change a card, buttons change the page). The menu is
/// AppKit's, so the button itself renders offscreen.
final class MenuAction: NSObject {
  let run: () -> Void
  init(_ run: @escaping () -> Void) { self.run = run }
  @objc func fire() { run() }
}

struct MenuButton: View {
  @Environment(\.palette) var p
  let icon: String?
  let title: String
  let options: [(String, Bool, () -> Void)]  // title, checked, action
  @State private var hover = false
  var body: some View {
    Button {
      let menu = NSMenu()
      var keep: [MenuAction] = []
      for o in options {
        let a = MenuAction(o.2)
        keep.append(a)
        let item = NSMenuItem(title: o.0, action: #selector(MenuAction.fire), keyEquivalent: "")
        item.target = a
        item.state = o.1 ? .on : .off
        item.representedObject = a
        menu.addItem(item)
      }
      menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
      _ = keep
    } label: {
      HStack(spacing: 6) {
        if let icon { Image(systemName: icon).font(.system(size: 12)).foregroundStyle(p.mutedFg) }
        Text(title).font(TS.captionMedium).foregroundStyle(p.fg)
        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(p.mutedFg)
      }
      .padding(.horizontal, 10).frame(height: 28)
      .background(hover ? p.hover : p.surface, in: RoundedRectangle(cornerRadius: 6))
      .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(p.surfaceBorder, lineWidth: 1))
      .contentShape(Rectangle())
    }
    .buttonStyle(PressStyle())
    .onHover { hover = $0 }
  }
}

/// Muted icon button (refresh, dashboard): 24 pt hit area, hover tint.
struct IconButton: View {
  @Environment(\.palette) var p
  let icon: String
  let help: String
  let action: () -> Void
  @State private var hover = false
  var body: some View {
    Button(action: action) {
      Image(systemName: icon).font(.system(size: 13)).foregroundStyle(hover ? p.fg : p.mutedFg)
        .frame(width: 26, height: 26)
        .background(hover ? p.hover : .clear, in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
    }
    .buttonStyle(PressStyle())
    .onHover { hover = $0 }
    .help(help)
  }
}

/// Text-only button (footer, row actions): caption medium, muted → ink on hover.
struct TextButton: View {
  @Environment(\.palette) var p
  let text: String
  var icon: String? = nil
  let action: () -> Void
  @State private var hover = false
  var body: some View {
    Button(action: action) {
      HStack(spacing: 5) {
        if let icon { Image(systemName: icon).font(.system(size: 11)) }
        Text(text).font(TS.captionMedium)
      }
      .foregroundStyle(hover ? p.fg : p.mutedFg)
      .padding(.horizontal, 6).padding(.vertical, 3)
      .background(hover ? p.hover : .clear, in: RoundedRectangle(cornerRadius: 4))
      .contentShape(Rectangle())
    }
    .buttonStyle(PressStyle())
    .onHover { hover = $0 }
  }
}

/// A table's inline bar: 8 pt tall, muted track, chart1 fill.
struct InlineBar: View {
  @Environment(\.palette) var p
  let fraction: Double
  var width: CGFloat = 160
  var body: some View {
    ZStack(alignment: .leading) {
      Capsule().fill(p.muted)
      Capsule().fill(p.chart[0]).frame(width: max(fraction > 0 ? 6 : 0, width * min(max(fraction, 0), 1)))
    }
    .frame(width: width, height: 8)
  }
}

struct Hairline: View {
  @Environment(\.palette) var p
  var vertical = false
  var body: some View {
    Rectangle().fill(p.border).frame(width: vertical ? 1 : nil, height: vertical ? nil : 1)
  }
}

/// ↗ shown on a hovered row that opens something.
struct HoverLink: View {
  @Environment(\.palette) var p
  let visible: Bool
  var body: some View {
    Image(systemName: "arrow.up.right").font(.system(size: 11, weight: .medium)).foregroundStyle(p.mutedFg).opacity(visible ? 1 : 0)
  }
}

// MARK: - 시작하기's look

/// 시작하기 (Setup.swift) has a look of its own, a quiet developer-tool one: deep ink-navy surfaces in dark, cool
/// porcelain greys in light, soft blue-grey text, ONE mint accent (a deeper teal in light, for contrast), 1 pt hairlines,
/// 10 pt cards, monospaced ids, paths and commands. The page injects `palette` (so the shared controls on it — fields,
/// pills, switches, channel rows — take these colours there only) and `ink` (what only the page draws). The dashboard,
/// 설정 and the guide keep `Palette.light` / `.dark`.
struct SetupInk {
  /// What the shared controls read on this page.
  let palette: Palette
  /// The one accent: the step in progress, done marks, the 시작 button.
  let accent: Color
  /// Text and glyphs on a solid accent.
  let onAccent: Color
  /// A wash of the accent: done badges, the ready 시작 bar.
  let accentSoft: Color
  /// Titles, a step above the body ink.
  let strong: Color
  /// Callout fills: something to look at, something that failed.
  let warnSoft: Color
  let badSoft: Color

  // Light: porcelain greys, slate ink, a deep teal (5:1 on white, white on it 5:1). Secondary and faint text at least as
  // legible as the dashboard's (6.4:1 and 4.6:1 on a card).
  static let light = SetupInk(
    palette: Palette(
      canvas: hex(0xf6f8f9), surface: hex(0xffffff), fg: hex(0x2a3640), mutedFg: hex(0x55616a), faint: hex(0x6b777f), muted: hex(0xedf1f3),
      hover: hex(0xf1f4f6), surfaceBorder: hex(0xdfe5e8), border: hex(0xebeff1), sidebar: hex(0xeef1f3), sidebarAccent: hex(0xe3e8eb),
      primary: hex(0x0a7d67), success: hex(0x2c7a48), warning: hex(0x8f6408), destructive: hex(0xbf4438), brand: hex(0x0a7d67),
      chart: Palette.light.chart, appShell: hex(0xf1f4f6)),
    accent: hex(0x0a7d67), onAccent: hex(0xffffff), accentSoft: hex(0xe4f3ee), strong: hex(0x141e26), warnSoft: hex(0xfbf4e4),
    badSoft: hex(0xfbeceb))
  // Dark: ink navy, blue-grey text (secondary 6.8:1, faint 4.6:1 on a card), mint (the switches and ticks a deeper
  // mint, so their white knob still reads).
  static let dark = SetupInk(
    palette: Palette(
      canvas: hex(0x08131d), surface: hex(0x0d1823), fg: hex(0xbfd0db), mutedFg: hex(0x8fa2ae), faint: hex(0x72848f), muted: hex(0x15222d),
      hover: hex(0x13202b), surfaceBorder: hex(0x1f2d39), border: hex(0x182531), sidebar: hex(0x0b1620), sidebarAccent: hex(0x15222d),
      primary: hex(0x4fdfbf), success: hex(0x57c99d), warning: hex(0xd8b45f), destructive: hex(0xe5706d), brand: hex(0x25a78a),
      chart: Palette.dark.chart, appShell: hex(0x07111b)),
    accent: hex(0x4fdfbf), onAccent: hex(0x06121b), accentSoft: hex(0x0f2a2f), strong: hex(0xe3edf3), warnSoft: hex(0x1f2018),
    badSoft: hex(0x231a20))
}

/// The page's type: a 22 pt title, 15 pt steps, 13 pt groups; monospaced for step numbers, ids, paths and commands.
enum SetupType {
  static let hero = Font.system(size: 22, weight: .semibold)
  static let step = Font.system(size: 15, weight: .semibold)
  static let group = Font.system(size: 13, weight: .semibold)
  static let number = Font.system(size: 11, weight: .semibold, design: .monospaced)
  static let mono = Font.system(size: 12, design: .monospaced)
  static let monoLabel = Font.system(size: 13, design: .monospaced)
}

private struct SetupInkKey: EnvironmentKey { static let defaultValue = SetupInk.light }
extension EnvironmentValues {
  var ink: SetupInk {
    get { self[SetupInkKey.self] }
    set { self[SetupInkKey.self] = newValue }
  }
}

/// 시작하기's tokens by the color scheme (as Themed does for the rest).
struct SetupThemed<C: View>: View {
  @Environment(\.colorScheme) var scheme
  @ViewBuilder var content: C
  var body: some View {
    let ink = scheme == .dark ? SetupInk.dark : SetupInk.light
    content.environment(\.palette, ink.palette).environment(\.ink, ink)
  }
}
