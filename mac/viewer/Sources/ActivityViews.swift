// Activity list views: one line per event, shared by the popover and the dashboard's 활동 기록 page.

import AppKit
import SwiftUI

struct Row: View {
  @Environment(\.palette) var p
  let e: Event
  let channel: String
  let content: String
  var height: CGFloat = 30
  /// Two lines where the width is short (the 440 pt popover): channel + time on top, the preview on its own line. One
  /// line where it is wide.
  var twoLine = false
  var forceHover = false
  @State private var open = false
  @State private var hover = false

  var body: some View {
    let l = look(e)
    let hot = hover || forceHover
    let tone: Color = l.tone == .bad ? p.destructive : l.tone == .faint ? p.faint : p.mutedFg
    VStack(alignment: .leading, spacing: 0) {
      if twoLine {
        VStack(alignment: .leading, spacing: 2) {
          HStack(spacing: 8) {
            Image(systemName: l.icon).font(.system(size: 13)).foregroundStyle(tone).frame(width: 16)
            Text(channel.isEmpty ? "—" : channel).font(TS.labelMedium).foregroundStyle(p.fg).lineLimit(1)
            if let word = l.word { Text(word).font(TS.labelMedium).foregroundStyle(p.destructive).fixedSize() }
            Spacer(minLength: 8)
            if e.link != nil { HoverLink(visible: hot) }
            Text(timeFmt.string(from: e.date)).font(.system(size: 12).monospacedDigit()).foregroundStyle(p.mutedFg)
          }
          Text(line).font(TS.caption).foregroundStyle(p.mutedFg).lineLimit(1).truncationMode(.tail).padding(.leading, 24)
        }
        .padding(.vertical, 7)
      } else {
        HStack(spacing: 8) {
          Image(systemName: l.icon).font(.system(size: 13)).foregroundStyle(tone).frame(width: 16)
          Text(channel.isEmpty ? "—" : channel).font(TS.labelMedium).foregroundStyle(p.fg).lineLimit(1)
            .frame(maxWidth: 180, alignment: .leading).fixedSize(horizontal: true, vertical: false).layoutPriority(0)
          if let word = l.word { Text(word).font(TS.labelMedium).foregroundStyle(p.destructive).fixedSize() }
          Text(line).font(TS.label).foregroundStyle(p.mutedFg).lineLimit(1).truncationMode(.tail).layoutPriority(1)
          Spacer(minLength: 8)
          if e.link != nil { HoverLink(visible: hot).fixedSize() }
          Text(timeFmt.string(from: e.date)).font(.system(size: 12).monospacedDigit()).foregroundStyle(p.mutedFg).fixedSize().layoutPriority(2)
        }
        .frame(height: height)
      }
      if open {
        Text(content).font(TS.label).foregroundStyle(p.fg.opacity(0.85)).fixedSize(horizontal: false, vertical: true)
          .textSelection(.enabled)
          .padding(.leading, 24).padding(.bottom, 6)
        HStack(spacing: 4) {
          if let link = e.link {
            TextButton(text: link.host?.contains("github") == true ? "GitHub에서 열기" : link.host?.contains("slack") == true ? "Slack에서 열기" : "열기",
              icon: "arrow.up.right") { NSWorkspace.shared.open(link) }
          }
          TextButton(text: "복사", icon: "doc.on.doc") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(content, forType: .string)
          }
          if let m = e.model, e.kind == "answer", e.status == "posted" {
            Text("\(e.route == "deep" ? "깊게" : "빠르게") · \(m)").font(.system(size: 11)).foregroundStyle(p.faint).padding(.leading, 6)
          }
        }
        .padding(.leading, 18).padding(.bottom, 8)
      }
    }
    .padding(.horizontal, 8)
    .background(RoundedRectangle(cornerRadius: 6).fill(hot || open ? p.hover : .clear))
    .contentShape(Rectangle())
    .onHover { hover = $0 }
    .onTapGesture { withAnimation(.easeOut(duration: 0.15)) { open.toggle() } }
    .help(l.badge)
  }

  /// The muted preview: who asked (channels), and what — newlines folded, colour emoji dropped.
  var line: String {
    let who = e.kind == "answer" && !channel.hasPrefix("DM") ? e.requester.map { "\($0) · " } ?? "" : ""
    return who + previewText(content.replacingOccurrences(of: "\n", with: " "))
  }
}

/// The grouped list (by day, newest first): shared by the popover and the dashboard's 활동 기록 page.
struct ActivityRows: View {
  @Environment(\.palette) var p
  @ObservedObject var store: Store
  let filter: Filter
  let showSkipped: Bool
  var limit: Int? = nil
  var rowHeight: CGFloat = 30
  var twoLine = false

  static func hiddenCount(_ store: Store, _ filter: Filter, _ showSkipped: Bool) -> Int {
    showSkipped ? 0 : store.events.filter { filter.keep($0) && $0.isNoise }.count
  }

  var groups: [(String, [Event])] {
    var out: [(String, [Event])] = []
    let shown = store.events.filter { filter.keep($0) && (showSkipped || !$0.isNoise) }.prefix(limit ?? Int.max)
    for e in shown {
      let k = dayLabel(e.date)
      if out.last?.0 == k { out[out.count - 1].1.append(e) } else { out.append((k, [e])) }
    }
    return out
  }

  var body: some View {
    let first = groups.first?.1.first?.id
    LazyVStack(alignment: .leading, spacing: 0) {
      ForEach(groups, id: \.0) { g in
        Text(g.0).font(TS.captionMedium).foregroundStyle(p.mutedFg)
          .padding(.top, 12).padding(.bottom, 4).padding(.horizontal, 8)
        ForEach(g.1) { e in
          Row(e: e, channel: store.channelName(e.channel), content: store.summary(e), height: rowHeight, twoLine: twoLine,
            forceHover: Env.hoverFirst && e.id == first)
        }
      }
      if groups.isEmpty {
        Text("기록 없음").font(TS.label).foregroundStyle(p.mutedFg).frame(maxWidth: .infinity).padding(.top, 40)
      }
    }
    .padding(.horizontal, 8)
    .padding(.bottom, 8)
  }
}

struct ContentView: View {
  @ObservedObject var store: Store
  var snapshot = false
  /// Opens the dashboard window (nil in snapshots).
  var onDashboard: (() -> Void)? = nil
  /// 봇 재시작 (nil when the app does not run the bot: snapshots, tests).
  var onRestartBot: (() -> Void)? = nil
  @State private var filter: Filter
  /// Skipped messages (people talking among themselves, off-topic) are most of the traffic: hidden unless asked.
  @State private var showSkipped = false

  init(store: Store, snapshot: Bool = false, filter: Filter = .all, onDashboard: (() -> Void)? = nil, onRestartBot: (() -> Void)? = nil) {
    self.store = store
    self.snapshot = snapshot
    self.onDashboard = onDashboard
    self.onRestartBot = onRestartBot
    _filter = State(initialValue: filter)
  }

  var body: some View {
    Themed {
      PopoverBody(store: store, snapshot: snapshot, onDashboard: onDashboard, onRestartBot: onRestartBot, filter: $filter, showSkipped: $showSkipped)
    }
  }
}

struct PopoverBody: View {
  @Environment(\.palette) var p
  @ObservedObject var store: Store
  let snapshot: Bool
  let onDashboard: (() -> Void)?
  let onRestartBot: (() -> Void)?
  @Binding var filter: Filter
  @Binding var showSkipped: Bool

  var hiddenCount: Int { ActivityRows.hiddenCount(store, filter, showSkipped) }
  /// SLACKME_TEST_ROW=one renders the one-line variant (for comparison); the popover default is two lines.
  var list: some View {
    ActivityRows(store: store, filter: filter, showSkipped: showSkipped, limit: snapshot ? 18 : nil, twoLine: Env.test("ROW") != "one")
  }

  var body: some View {
    VStack(spacing: 0) {
      VStack(alignment: .leading, spacing: 10) {
        HStack(alignment: .center, spacing: 8) {
          Text(AppInfo.name).font(.system(size: 15, weight: .semibold)).foregroundStyle(p.fg)
          Spacer()
          Text(store.botText).font(TS.captionMedium).foregroundStyle(p.level(store.botLevel))
          if let onDashboard { IconButton(icon: "chart.bar", help: "대시보드", action: onDashboard) }
        }
        Text(subline).font(TS.caption).foregroundStyle(p.mutedFg)
        if !store.configured {
          HStack(spacing: 8) {
            Image(systemName: "person.crop.circle.badge.plus").font(.system(size: 13)).foregroundStyle(p.mutedFg)
            Text("설정을 마치면 봇이 시작해요").font(TS.caption).foregroundStyle(p.fg)
            Spacer(minLength: 0)
            if let onDashboard { TextButton(text: "설정 열기", icon: "arrow.right", action: onDashboard) }
          }
          .padding(.horizontal, 10).padding(.vertical, 8)
          .background(p.muted.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
        }
        HStack(spacing: 8) {
          Seg(items: Filter.allCases.map { ($0, $0.rawValue) }, selection: $filter)
          Spacer(minLength: 0)
          if hiddenCount > 0 || showSkipped {
            TextButton(text: showSkipped ? "건너뜀 숨기기" : "건너뜀 \(hiddenCount)") { showSkipped.toggle() }
          }
        }
      }
      .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 12)
      Hairline()
      if snapshot { list } else { ScrollView { list } }
      Hairline()
      HStack(spacing: 2) {
        TextButton(text: "기록 폴더", icon: "folder") { NSWorkspace.shared.open(stateDir) }
        TextButton(text: "새로고침", icon: "arrow.clockwise") { store.reload() }
        Spacer()
        if let onRestartBot { TextButton(text: "봇 재시작", icon: "arrow.triangle.2.circlepath", action: onRestartBot) }
        // Asks first, then stops the bot and the watcher too (AppDelegate.applicationShouldTerminate).
        TextButton(text: "종료") { NSApp.terminate(nil) }
      }
      .padding(.horizontal, 10).padding(.vertical, 8)
    }
    .frame(width: 440)
    .frame(height: snapshot ? nil : 600)
    .background(snapshot ? p.surface : Color.clear)
  }

  var subline: String {
    var s = "오늘 보낸 메시지 \(store.sentToday)"
    if let d = store.lastActivity { s += " · 마지막 활동 \(dayLabel(d) == "오늘" ? "" : dayLabel(d) + " ")\(timeFmt.string(from: d))" }
    return s
  }
}
