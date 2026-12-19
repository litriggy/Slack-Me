// 전체 디스크 접근 권한 by dragging an icon: the watcher app (AppInfo.watcherName; Contents/Helpers in a shared build, the
// checkout's mac/ in a dev one) reads Slack's notification records, which macOS keeps behind Full Disk Access. 권한 설정
// 열기 (설정 › 확인 간격, the first-run guide) opens System Settings at that list and shows a small floating panel with
// the watcher's own icon, dragged as its app bundle the way Finder drags it. The panel follows what the 알림 감시 row is
// made of (Probe: the watcher running, watcher.log's read state) on a poll of its own (the dashboard's stops with its
// window) and closes itself, after a short 권한을 받았어요, once the watcher reads.

import AppKit
import SwiftUI

/// What the panel shows.
enum FDAPanelState: String, Equatable {
  /// This install runs no watcher: nothing to grant (the panel is not shown).
  case noWatcher
  /// The watcher app is not where the install keeps it (a checkout that never built it).
  case missing
  /// 즉시 깨우기 is off: the grant can be given, but no watcher runs that could confirm it.
  case off
  /// Drag the icon into the list and turn its switch on.
  case ask
  /// The watcher was started again to take the grant: its first read is awaited.
  case checking
  /// The watcher reads Slack's records.
  case done
}

enum FullDiskAccess {
  /// System Settings › 개인정보 보호 및 보안 › 전체 디스크 접근 권한.
  static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!
  static let settingsBundleID = "com.apple.systempreferences"
  /// How long after 감시 앱 다시 시작 the panel waits for the first read before it asks again.
  static let checkWindow: TimeInterval = 20
  /// How long 권한을 받았어요 shows before the panel closes itself.
  static let successHold: TimeInterval = 2
  /// The panel: one size for every state.
  static let panelSize = CGSize(width: 340, height: 184)
  /// Over every normal window (System Settings' too), on whichever Space the list is open, and never taking the focus
  /// from it: clicks and drags work without bringing this app forward.
  static let panelStyle: NSWindow.StyleMask = [.borderless, .nonactivatingPanel]
  static let panelLevel: NSWindow.Level = .floating
  static let panelSpaces: NSWindow.CollectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

  /// The panel's state (pure): from the watcher this install runs (AppPaths.watcherSpec), whether its app is there, and
  /// the 알림 감시 row's own inputs (Probe.watcherAlive, Probe.watcherRead). Access works once the running watcher reads.
  static func state(spec: WatcherSpec?, appExists: Bool, alive: Bool, read: WatcherRead?, restartedAt: Date?, now: Date) -> FDAPanelState {
    guard let spec else { return .noWatcher }
    guard appExists else { return .missing }
    guard spec.enabled else { return .off }
    if alive && read == .reading { return .done }
    if let r = restartedAt, now.timeIntervalSince(r) >= 0, now.timeIntervalSince(r) < checkWindow { return .checking }
    return .ask
  }

  /// What the icon drags: the watcher app's bundle as a file URL (a folder's, as Finder writes it).
  static func dragURL(_ app: URL) -> URL { URL(fileURLWithPath: app.path, isDirectory: true) }

  /// Copy (what the list takes), link and generic outside this app; never move or delete, so a drop on a Finder folder
  /// cannot take the watcher out of the app. Nothing inside this app takes it.
  static func dragOperations(outside: Bool) -> NSDragOperation { outside ? [.copy, .link, .generic] : [] }

  /// A CoreGraphics window frame (top-left origin, y down) in AppKit's screen coordinates (the primary display's
  /// bottom-left origin, y up).
  static func appKitRect(_ r: CGRect, primaryHeight: CGFloat) -> CGRect {
    CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
  }

  /// Where the panel goes beside a window (AppKit coordinates): to its right, else its left (near its top, under its
  /// toolbar), else under it, else over its lower right corner; always inside the screen's visible frame.
  static func placement(panel: CGSize, beside w: CGRect, visible v: CGRect, gap: CGFloat = 12) -> CGPoint {
    func clampX(_ x: CGFloat) -> CGFloat { min(max(x, v.minX), v.maxX - panel.width) }
    func clampY(_ y: CGFloat) -> CGFloat { min(max(y, v.minY), v.maxY - panel.height) }
    let top = clampY(w.maxY - panel.height - 56)
    if w.maxX + gap + panel.width <= v.maxX { return CGPoint(x: w.maxX + gap, y: top) }
    if w.minX - gap - panel.width >= v.minX { return CGPoint(x: w.minX - gap - panel.width, y: top) }
    if w.minY - gap - panel.height >= v.minY { return CGPoint(x: clampX(w.maxX - panel.width), y: w.minY - gap - panel.height) }
    return CGPoint(x: clampX(w.maxX - panel.width - 16), y: clampY(w.minY + 16))
  }

  /// System Settings' main window (AppKit coordinates) and its screen; nil until it is on screen. Window bounds and
  /// owners need no permission (titles would: none is read).
  @MainActor
  static func settingsWindow() -> (frame: CGRect, screen: NSScreen?)? {
    guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: settingsBundleID).first,
      let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
      let primary = NSScreen.screens.first?.frame.height
    else { return nil }
    let frames = list.filter {
      ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == app.processIdentifier && ($0[kCGWindowLayer as String] as? NSNumber)?.intValue == 0
    }
    .compactMap { ($0[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) } }
    .filter { $0.width > 200 && $0.height > 200 }
    guard let cg = frames.max(by: { $0.width * $0.height < $1.width * $1.height }) else { return nil }
    let frame = appKitRect(cg, primaryHeight: primary)
    func overlap(_ s: NSScreen) -> CGFloat {
      let i = s.frame.intersection(frame)
      return i.isNull ? 0 : i.width * i.height
    }
    return (frame, NSScreen.screens.max { overlap($0) < overlap($1) })
  }

  /// 감시 앱 다시 시작: macOS gives a running program the grant only once it starts again. This install's watcher only
  /// (its exact path and data root, isOurWatcher); the supervisor starts it again a moment later, with its arguments.
  @discardableResult
  static func restartWatcher() -> Bool {
    guard let w = AppPaths.watcherSpec(), w.enabled else { return false }
    let running = ourWatchers(w)
    running.forEach { kill($0, SIGTERM) }
    return !running.isEmpty
  }
}

/// 권한 설정 열기 (설정 › 확인 간격, the first-run guide): System Settings at Full Disk Access, and the panel with the
/// watcher's icon to drag into its list.
@MainActor
func openWatcherPermission() {
  NSWorkspace.shared.open(FullDiskAccess.settingsURL)
  FullDiskAccessPanel.shared.show(anchor: NSApp.keyWindow ?? NSApp.mainWindow)
}

// MARK: - The panel

@MainActor
final class FDAPanelModel: ObservableObject {
  @Published var state = FDAPanelState.ask
  /// The watcher runs (감시 앱 다시 시작 is offered only then).
  @Published var alive = false
  let name: String
  let path: String
  let icon: NSImage
  /// What the icon drags: the watcher app's bundle (nil while it is missing).
  let dragURL: URL?
  var close: () -> Void = {}
  var restart: () -> Void = {}
  var reveal: () -> Void = {}

  init(app: URL, name: String = AppInfo.watcherName) {
    self.name = name
    path = app.path
    icon = NSWorkspace.shared.icon(forFile: app.path)
    dragURL = FileManager.default.fileExists(atPath: app.path) ? FullDiskAccess.dragURL(app) : nil
  }
}

/// The panel's face: the watcher's icon (dragged as its app), its name, what to do, and how it went.
struct FDAPanelView: View {
  @Environment(\.palette) var p
  @ObservedObject var m: FDAPanelModel
  /// Offscreen (selftest, snapshots): the icon without the AppKit drag view over it.
  var snapshot = false

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(alignment: .center, spacing: 12) {
        icon
        VStack(alignment: .leading, spacing: 2) {
          Text(m.name).font(TS.bodyMedium).foregroundStyle(p.fg).lineLimit(1).truncationMode(.middle)
          Text("알림 감시 앱").font(TS.caption).foregroundStyle(p.mutedFg)
        }
        Spacer(minLength: 4)
        IconButton(icon: "xmark", help: "닫기") { m.close() }
      }
      message
      Spacer(minLength: 0)
    }
    .padding(16)
    .frame(width: FullDiskAccess.panelSize.width, height: FullDiskAccess.panelSize.height, alignment: .topLeading)
    .background(p.surface, in: RoundedRectangle(cornerRadius: 12))
    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(p.surfaceBorder, lineWidth: 1))
  }

  var icon: some View {
    Image(nsImage: m.icon).resizable().interpolation(.high).aspectRatio(contentMode: .fit).frame(width: 56, height: 56)
      .overlay {
        if !snapshot, let url = m.dragURL { FileDragIcon(url: url, image: m.icon, label: "\(m.name) 아이콘 · 전체 디스크 접근 권한 목록으로 끌어다 놓아요") }
      }
      .help(m.dragURL == nil ? "" : "끌어서 시스템 설정의 목록에 놓아요")
  }

  @ViewBuilder var message: some View {
    switch m.state {
    case .done:
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Image(systemName: "checkmark.circle.fill").font(.system(size: 14)).foregroundStyle(p.success)
        VStack(alignment: .leading, spacing: 3) {
          Text("권한을 받았어요").font(TS.bodyMedium).foregroundStyle(p.fg)
          Text("이제 Slack 알림이 뜨면 바로 확인해요").font(TS.caption).foregroundStyle(p.mutedFg)
        }
      }
    case .checking:
      VStack(alignment: .leading, spacing: 6) {
        HStack(spacing: 8) {
          Spinner()
          Text("감시 앱을 다시 시작했어요 · 확인하는 중…").font(TS.label).foregroundStyle(p.fg)
        }
        Text("권한이 있으면 몇 초 안에 끝나요").font(TS.caption).foregroundStyle(p.mutedFg)
      }
    case .missing:
      VStack(alignment: .leading, spacing: 4) {
        Text("감시 앱을 찾지 못했어요").font(TS.bodyMedium).foregroundStyle(p.warning)
        Text(shortPath(m.path)).font(TS.caption.monospaced()).foregroundStyle(p.mutedFg).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
      }
    case .noWatcher:
      Text("이 설치는 감시 앱을 돌리지 않아요").font(TS.label).foregroundStyle(p.mutedFg)
    case .ask, .off:
      VStack(alignment: .leading, spacing: 6) {
        Text("이 아이콘을 목록으로 끌어다 놓고 스위치를 켜 주세요").font(TS.bodyMedium).foregroundStyle(p.fg).fixedSize(horizontal: false, vertical: true)
        Text(m.state == .off ? "즉시 깨우기가 꺼져 있어 여기서는 확인하지 못해요 · 설정 › 확인 간격에서 켜 주세요" : "시스템 설정 › 개인정보 보호 및 보안 › 전체 디스크 접근 권한")
          .font(TS.caption).foregroundStyle(p.mutedFg).fixedSize(horizontal: false, vertical: true)
        HStack(spacing: 2) {
          if m.state == .ask && m.alive {
            TextButton(text: "감시 앱 다시 시작", icon: "arrow.clockwise") { m.restart() }
              .help("스위치를 켠 뒤에도 그대로면 눌러 주세요 · macOS는 다시 시작한 감시 앱에 권한을 줘요")
          }
          TextButton(text: "Finder에서 보기", icon: "folder") { m.reveal() }.help("끌어다 놓기가 안 되면 Finder에서 끌어 와도 돼요")
          Spacer(minLength: 0)
        }
        .padding(.leading, -6)  // the buttons' own inset: their text lines up with the lines above
      }
    }
  }
}

/// The icon as a drag source over the drawn one: its app bundle, written as Finder writes a file (NSURL: the file URL
/// and the older filename flavours). It takes the first click and never moves the window, so a drag starts even while
/// System Settings is the active app.
final class FileDragView: NSView, NSDraggingSource {
  var url: URL?
  var image: NSImage?
  private var downAt: NSPoint?

  override var mouseDownCanMoveWindow: Bool { false }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func resetCursorRects() { if url != nil { addCursorRect(bounds, cursor: .openHand) } }
  override func mouseDown(with event: NSEvent) { downAt = convert(event.locationInWindow, from: nil) }
  override func mouseUp(with event: NSEvent) { downAt = nil }

  override func mouseDragged(with event: NSEvent) {
    guard let url, let start = downAt else { return }
    let at = convert(event.locationInWindow, from: nil)
    guard hypot(at.x - start.x, at.y - start.y) >= 3 else { return }
    downAt = nil
    let item = NSDraggingItem(pasteboardWriter: url as NSURL)
    item.setDraggingFrame(bounds, contents: image)
    beginDraggingSession(with: [item], event: event, source: self).animatesToStartingPositionsOnCancelOrFail = true
  }

  func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
    FullDiskAccess.dragOperations(outside: context == .outsideApplication)
  }
}

struct FileDragIcon: NSViewRepresentable {
  let url: URL
  let image: NSImage
  let label: String
  func makeNSView(context: Context) -> FileDragView {
    let v = FileDragView()
    v.setAccessibilityRole(.image)
    update(v)
    return v
  }
  func updateNSView(_ v: FileDragView, context: Context) { update(v) }
  private func update(_ v: FileDragView) {
    v.url = url
    v.image = image
    v.setAccessibilityLabel(label)
    v.window?.invalidateCursorRects(for: v)
  }
}

/// The first click on the panel works while another app is active (its buttons, not only the icon).
final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// One panel at a time: shown by 권한 설정 열기, placed beside System Settings' window once it is on screen (then left
/// where the owner puts it), polling the watcher's state until it reads or the panel is closed.
@MainActor
final class FullDiskAccessPanel {
  static let shared = FullDiskAccessPanel()
  private var panel: NSPanel?
  private var model: FDAPanelModel?
  private var timer: Timer?
  private var ticks = 0
  private var shownAt = Date.distantPast
  private var besideSettings = false
  private var restartedAt: Date?
  private var closing = false

  /// The panel as it is shown live (also drawn offscreen by --fda-snapshot).
  static func makePanel(_ m: FDAPanelModel) -> NSPanel {
    let host = FirstClickHostingView(rootView: Themed { FDAPanelView(m: m) })
    let panel = NSPanel(contentRect: NSRect(origin: .zero, size: FullDiskAccess.panelSize), styleMask: FullDiskAccess.panelStyle, backing: .buffered, defer: false)
    panel.title = "\(AppInfo.watcherName) 전체 디스크 접근 권한"  // never the dashboard's title (appPolicyUpdate)
    panel.isFloatingPanel = true
    panel.level = FullDiskAccess.panelLevel
    panel.collectionBehavior = FullDiskAccess.panelSpaces
    panel.hidesOnDeactivate = false  // a panel hides when its app goes to the back, which is what opening System Settings does
    panel.becomesKeyOnlyIfNeeded = true
    panel.isMovableByWindowBackground = true
    panel.isReleasedWhenClosed = false
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.animationBehavior = .utilityWindow
    panel.contentView = host
    host.frame = NSRect(origin: .zero, size: FullDiskAccess.panelSize)
    return panel
  }

  func show(anchor: NSWindow?) {
    guard let spec = AppPaths.watcherSpec() else { return }
    if model == nil {
      let m = FDAPanelModel(app: spec.app)
      m.close = { [weak self] in self?.close() }
      m.restart = { [weak self] in self?.restartWatcher() }
      m.reveal = { NSWorkspace.shared.activateFileViewerSelecting([spec.app]) }
      model = m
    }
    guard let m = model else { return }
    closing = false
    refresh()
    let fresh = panel == nil
    if fresh { panel = Self.makePanel(m) }
    if fresh || panel?.isVisible != true { place(beside: anchor?.frame, screen: anchor?.screen) }
    besideSettings = false
    shownAt = Date()
    panel?.orderFrontRegardless()
    panel?.invalidateShadow()
    ticks = 0
    timer?.invalidate()
    timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
  }

  func close() {
    timer?.invalidate()
    timer = nil
    // Its own 닫기 button is still handling the click: the window goes away on the next turn of the run loop.
    let gone = (panel, model)
    gone.0?.orderOut(nil)
    DispatchQueue.main.async { _ = gone }
    panel = nil
    model = nil
    restartedAt = nil
    closing = false
  }

  private func tick() {
    ticks += 1
    // System Settings opens a moment after the button: the panel moves beside its window once, then stays put.
    if !besideSettings, Date().timeIntervalSince(shownAt) < 8, let s = FullDiskAccess.settingsWindow() {
      besideSettings = true
      place(beside: s.frame, screen: s.screen)
    }
    if ticks % 3 == 0 { refresh() }
  }

  /// The watcher's state, as the 알림 감시 row reads it; 권한을 받았어요 for a moment, then the panel closes.
  private func refresh() {
    guard let m = model else { return }
    let spec = AppPaths.watcherSpec()
    let probe = Probe.read()
    let state = FullDiskAccess.state(
      spec: spec, appExists: spec.map { FileManager.default.fileExists(atPath: $0.app.path) } ?? false, alive: probe.watcherAlive,
      read: probe.watcherRead, restartedAt: restartedAt, now: Date())
    if m.alive != probe.watcherAlive { m.alive = probe.watcherAlive }
    if m.state != state { m.state = state }
    guard state == .done, !closing else { return }
    closing = true
    DispatchQueue.main.asyncAfter(deadline: .now() + FullDiskAccess.successHold) { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.closing, self.model?.state == .done else { return }
        self.close()
      }
    }
  }

  private func restartWatcher() {
    restartedAt = Date()
    FullDiskAccess.restartWatcher()
    refresh()
  }

  private func place(beside frame: CGRect?, screen: NSScreen?) {
    guard let panel else { return }
    let visible = (screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? .zero
    let size = panel.frame.size
    let origin =
      frame.map { FullDiskAccess.placement(panel: size, beside: $0, visible: visible) }
      ?? CGPoint(x: visible.maxX - size.width - 24, y: visible.maxY - size.height - 24)
    panel.setFrameOrigin(origin)
  }
}

#if SLACKME_SELFTEST
// MARK: - Offscreen

/// `SlackMe --fda-snapshot <out.png> [--appearance dark] [--fda-state ask|checking|done|off|missing|noWatcher]`: the
/// panel as it is shown live (makePanel), drawn through its own window without ever showing it. The icon is this
/// install's watcher's, else this app's.
@MainActor
func fdaSnapshot(_ out: String, dark: Bool, state: String?) -> Bool {
  _ = NSApplication.shared
  NSApp.setActivationPolicy(.prohibited)
  let spec = AppPaths.watcherSpec()
  let m = FDAPanelModel(app: spec.map(\.app) ?? Bundle.main.bundleURL)
  m.state = state.flatMap(FDAPanelState.init(rawValue:)) ?? .ask
  m.alive = true
  let panel = FullDiskAccessPanel.makePanel(m)
  panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
  guard let view = panel.contentView else { return false }
  let settle = Date().addingTimeInterval(0.5)
  while Date() < settle { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
  view.layoutSubtreeIfNeeded()
  guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
  view.cacheDisplay(in: view.bounds, to: rep)
  guard let png = rep.representation(using: .png, properties: [:]) else { return false }
  return (try? png.write(to: URL(fileURLWithPath: out))) != nil
}

/// The share of a picture's pixels that differ from its first one (the card's fill): 0 for a blank picture.
func inkedShare(_ cg: CGImage) -> Double {
  let w = cg.width, h = cg.height
  guard w > 0, h > 0, let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
  else { return 0 }
  ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
  guard let data = ctx.data else { return 0 }
  let px = data.bindMemory(to: UInt8.self, capacity: w * h * 4)
  // The card's fill, a little inside its rounded corner.
  let at = (min(12, h - 1) * w + min(12, w - 1)) * 4
  let base = (Int(px[at]), Int(px[at + 1]), Int(px[at + 2]), Int(px[at + 3]))
  var differ = 0
  for i in stride(from: 0, to: w * h * 4, by: 4) {
    let d = abs(Int(px[i]) - base.0) + abs(Int(px[i + 1]) - base.1) + abs(Int(px[i + 2]) - base.2) + abs(Int(px[i + 3]) - base.3)
    if d > 24 { differ += 1 }
  }
  return Double(differ) / Double(w * h)
}

// MARK: - Selftest

/// The pure parts (what is opened and dragged, status → state, where the panel goes, how it floats) and the panel's
/// face drawn offscreen in each state. You cannot grant Full Disk Access from a test: nothing here opens a window,
/// System Settings or Finder, or signals a process. Made-up paths only.
@MainActor
func fullDiskAccessSelftest(_ check: (String, Bool) -> Void) {
  check("fda: System Settings opens at Full Disk Access",
    FullDiskAccess.settingsURL.absoluteString == "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")
  let shipped = AppPaths.watcherSpec(
    mode: .bundled, dataRoot: "/d", repo: nil, bundlePath: "/A.app", name: "W", config: "/d/config/bot.json", enabled: true)
  let dev = AppPaths.watcherSpec(mode: .dev, dataRoot: "/home/o/repo", repo: "/home/o/repo", bundlePath: "/B.app", name: "W", config: "/c.json", enabled: true)
  let shippedURL = shipped.map { FullDiskAccess.dragURL($0.app) }
  check("fda: the icon drags the watcher app itself (a shared build's Contents/Helpers, a checkout's mac/), as a folder's file URL",
    shippedURL?.isFileURL == true && shippedURL?.path == "/A.app/Contents/Helpers/W.app" && shippedURL?.hasDirectoryPath == true
      && shippedURL?.pathExtension == "app" && dev.map { FullDiskAccess.dragURL($0.app).path } == "/home/o/repo/mac/W.app")
  let outside = FullDiskAccess.dragOperations(outside: true)
  check("fda: the drag offers copy (and link, generic) outside the app, never move or delete; nothing inside",
    outside.contains(.copy) && outside.contains(.generic) && outside.contains(.link) && !outside.contains(.move) && !outside.contains(.delete)
      && FullDiskAccess.dragOperations(outside: false).isEmpty)
  check("fda: the missing watcher's model drags nothing",
    FDAPanelModel(app: URL(fileURLWithPath: "/nonexistent-fake/W.app"), name: "W").dragURL == nil
      && FDAPanelModel(app: Bundle.main.bundleURL, name: "W").dragURL?.path == Bundle.main.bundleURL.path)

  // Status → panel state.
  let now = Date(timeIntervalSince1970: 1_800_000_000)
  let off = AppPaths.watcherSpec(mode: .bundled, dataRoot: "/d", repo: nil, bundlePath: "/A.app", name: "W", config: "/d/config/bot.json", enabled: false)
  func state(_ spec: WatcherSpec?, exists: Bool = true, alive: Bool = true, _ read: WatcherRead?, restarted: Double? = nil) -> FDAPanelState {
    FullDiskAccess.state(spec: spec, appExists: exists, alive: alive, read: read, restartedAt: restarted.map { now.addingTimeInterval(-$0) }, now: now)
  }
  check("fda state: no watcher, a missing app, 즉시 깨우기 off",
    state(nil, .reading) == .noWatcher && state(shipped, exists: false, .reading) == .missing && state(off, .reading) == .off)
  check("fda state: asks while macOS refuses or holds the read, before any read, or with no watcher running",
    state(shipped, .denied) == .ask && state(shipped, .waiting(since: now)) == .ask && state(shipped, nil) == .ask
      && state(shipped, alive: false, .reading) == .ask)
  check("fda state: done only when the running watcher reads",
    state(shipped, .reading) == .done && state(shipped, .reading, restarted: 3) == .done)
  check("fda state: checking for a while after 감시 앱 다시 시작, then asks again",
    state(shipped, .denied, restarted: 3) == .checking && state(shipped, nil, restarted: 19) == .checking
      && state(shipped, .denied, restarted: 25) == .ask)

  // Where it goes: beside System Settings' window, inside the visible frame.
  let panel = FullDiskAccess.panelSize
  let screen = CGRect(x: 0, y: 0, width: 1440, height: 875)
  check("fda place: a CoreGraphics frame turned into AppKit's coordinates",
    FullDiskAccess.appKitRect(CGRect(x: 100, y: 50, width: 700, height: 600), primaryHeight: 900) == CGRect(x: 100, y: 250, width: 700, height: 600))
  let right = FullDiskAccess.placement(panel: panel, beside: CGRect(x: 370, y: 100, width: 715, height: 650), visible: screen)
  let left = FullDiskAccess.placement(panel: panel, beside: CGRect(x: 760, y: 100, width: 660, height: 650), visible: screen)
  let below = FullDiskAccess.placement(panel: panel, beside: CGRect(x: 0, y: 300, width: 1440, height: 575), visible: screen)
  let over = FullDiskAccess.placement(panel: panel, beside: screen, visible: screen)
  check("fda place: right of the window near its top, else left, else under it, else over its lower right corner",
    right == CGPoint(x: 1097, y: 750 - panel.height - 56) && left == CGPoint(x: 760 - 12 - panel.width, y: 750 - panel.height - 56)
      && below == CGPoint(x: 1440 - panel.width, y: 300 - 12 - panel.height) && over == CGPoint(x: 1440 - panel.width - 16, y: 16))
  check("fda panel: non-activating, floating over System Settings, on every Space",
    FullDiskAccess.panelStyle.contains(.nonactivatingPanel) && FullDiskAccess.panelLevel == .floating
      && FullDiskAccess.panelSpaces.contains(.canJoinAllSpaces))

  // Its face, drawn offscreen in each state (ImageRenderer: no window, as --make-icon draws).
  var drawn: [String] = []
  for st in [FDAPanelState.ask, .off, .checking, .done, .missing] {
    for dark in [false, true] {
      let m = FDAPanelModel(app: Bundle.main.bundleURL, name: "FakeWatcher")
      m.state = st
      m.alive = true
      let r = ImageRenderer(content: Themed { FDAPanelView(m: m, snapshot: true) }.environment(\.colorScheme, dark ? .dark : .light))
      r.scale = 1
      guard let cg = r.cgImage, cg.width == Int(panel.width), cg.height == Int(panel.height), inkedShare(cg) > 0.02 else { continue }
      drawn.append("\(st.rawValue)\(dark ? "-dark" : "")")
    }
  }
  check("fda panel: draws offscreen in every state, light and dark (\(drawn.count)/10)", drawn.count == 10)
}
#endif
