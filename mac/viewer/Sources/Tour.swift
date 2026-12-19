// PR review tours: the bot's src/review-tour.ts builds one standalone HTML walkthrough per review (after pr-tour,
// MIT) into state/review-tours/. They hold real code from private repos, so they never leave this Mac: the dashboard's
// PR 리뷰 page shows one in place of its list, in a web view that keeps no website data, loads nothing from the
// network (every http(s) request is blocked) and sends clicked links to the default browser.

import AppKit
import SwiftUI
import WebKit

enum Tours {
  static var dir: URL { stateDir.appendingPathComponent("review-tours") }

  /// The newest tour of repo#number: "<repo name>-<number>-<sha7>.html" (one file per reviewed commit).
  static func latest(repo: String, number: Int) -> URL? {
    let name = (repo.split(separator: "/").last.map(String.init) ?? repo).lowercased()
    let prefix = "\(name)-\(number)-"
    let keys: [URLResourceKey] = [.contentModificationDateKey]
    guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys) else { return nil }
    func mtime(_ u: URL) -> Date { (try? u.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast }
    return files.filter { $0.pathExtension == "html" && $0.lastPathComponent.lowercased().hasPrefix(prefix) }.max { mtime($0) < mtime($1) }
  }
}

/// A tour open in the dashboard (DashboardModel.tour): the PR 리뷰 page shows it in place of the list.
struct TourRef: Equatable {
  let file: URL
  let title: String
  var github: URL?
  var slack: URL?
}

/// The locked-down web view's policy: only its tour file loads; web links go to the default browser; window.open
/// never opens anything in the app.
@MainActor
final class TourWeb: NSObject, WKNavigationDelegate, WKUIDelegate {
  private static var noNetwork: WKContentRuleList?
  var file: URL
  init(file: URL) { self.file = file }

  /// Compiled once at launch: blocks every http(s) load inside tours (a second layer behind the navigation policy and
  /// the page's own CSP).
  static func prepare() {
    let rules = #"[{"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}}]"#
    WKContentRuleListStore.default().compileContentRuleList(forIdentifier: AppInfo.bundleID + ".tour-no-network", encodedContentRuleList: rules) { list, _ in
      DispatchQueue.main.async { MainActor.assumeIsolated { noNetwork = list } }
    }
  }

  static func makeWebView(policy: TourWeb?) -> WKWebView {
    let cfg = WKWebViewConfiguration()
    cfg.websiteDataStore = .nonPersistent()  // no cookies, storage or IndexedDB left behind
    if let r = noNetwork { cfg.userContentController.add(r) }
    let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 820), configuration: cfg)
    web.navigationDelegate = policy
    web.uiDelegate = policy
    return web
  }

  func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
    guard let url = action.request.url else { return .cancel }
    if url.isFileURL, url.standardizedFileURL.path == file.standardizedFileURL.path { return .allow }  // the tour and its #steps
    if url.scheme == "about" { return .allow }
    if action.navigationType == .linkActivated, ["http", "https"].contains(url.scheme ?? "") { NSWorkspace.shared.open(url) }
    return .cancel
  }

  func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
    if let url = action.request.url, ["http", "https"].contains(url.scheme ?? "") { NSWorkspace.shared.open(url) }
    return nil
  }
}

/// The tour inside the dashboard's page area. It reloads only when another tour is chosen, so the dashboard's 3 s
/// refresh never resets the step being read.
struct TourWebView: NSViewRepresentable {
  let file: URL
  func makeCoordinator() -> TourWeb { TourWeb(file: file) }
  func makeNSView(context: Context) -> WKWebView {
    let web = TourWeb.makeWebView(policy: context.coordinator)
    web.loadFileURL(file, allowingReadAccessTo: file)
    return web
  }
  func updateNSView(_ web: WKWebView, context: Context) {
    guard context.coordinator.file != file else { return }
    context.coordinator.file = file
    web.loadFileURL(file, allowingReadAccessTo: file)
  }
}

/// A Dock icon and menu bar while the dashboard is open; menu-bar-only otherwise.
@MainActor
func appPolicyUpdate() {
  let open = NSApp.windows.contains { $0.isVisible && $0.title == dashboardTitle }
  NSApp.setActivationPolicy(open ? .regular : .accessory)
}

#if SLACKME_SELFTEST
/// `SlackMe --tour-snapshot <tour.html> <out.png>`: renders a tour offscreen through the same locked-down web view
/// and writes a PNG (WKWebView.takeSnapshot: the app's own pixels, no screen-recording permission).
@MainActor
func tourSnapshot(_ html: String, _ out: String) -> Bool {
  _ = NSApplication.shared
  NSApp.setActivationPolicy(.prohibited)
  TourWeb.prepare()
  let deadline = Date().addingTimeInterval(3)
  while Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }  // let the rule list compile
  final class Loaded: NSObject, WKNavigationDelegate {
    var done = false
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done = true }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { done = true }
  }
  let web = TourWeb.makeWebView(policy: nil)
  let loaded = Loaded()
  web.navigationDelegate = loaded
  // "<path>#s1" opens that step (the page reads its address).
  let parts = html.split(separator: "#", maxSplits: 1).map(String.init)
  let file = URL(fileURLWithPath: parts[0])
  var target = file
  if parts.count == 2, var c = URLComponents(url: file, resolvingAgainstBaseURL: false) {
    c.fragment = parts[1]
    target = c.url ?? file
  }
  web.loadFileURL(target, allowingReadAccessTo: file)
  let end = Date().addingTimeInterval(20)
  while !loaded.done && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
  let settle = Date().addingTimeInterval(1.5)  // the page's own script lays out the steps after load
  while Date() < settle { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
  var png: Data?
  web.takeSnapshot(with: nil) { image, _ in
    if let cg = image?.cgImage(forProposedRect: nil, context: nil, hints: nil) { png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) }
  }
  let shotEnd = Date().addingTimeInterval(10)
  while png == nil && Date() < shotEnd { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
  guard let png, (try? png.write(to: URL(fileURLWithPath: out))) != nil else { return false }
  return true
}
#endif
