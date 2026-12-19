// 문서 › 자료: design docs and meeting notes the owner adds (private/knowledge-hub/PLAN.md §3.2, §3.4). The app reads
// state/docs/<id>/meta.json for the list (title, kind, project, date, status: never the document's text) and opens a
// finished summary in the knowledge folder (named <label>/docs/<name>.md, under the folder or one it had before, and
// only a regular file inside the folder's real path). Adding and deleting go through the save tool only (doc-import /
// doc-delete, agent D): the app turns a dropped or picked file into text (md and txt as they are, pdf with PDFKit, docx
// and rtf with NSAttributedString, html with a local tag stripper so nothing it references is ever fetched) or takes
// pasted text, asks for title, kind, project and date, and sends the text (NFC) plus the original (≤ 25 MB), which stays
// in state/docs. A link (PLAN §9–10: a Notion or Confluence page) goes as doc-import-link (agent L) once LinkRules, the
// bot's URL rules mirrored, let it through; the bot reads the page with the main model's connectors, so its meta carries
// sourceURL and no text (chars 0) until then: "가져오는 중" (truncated: "일부만 가져왔어요"). A row opens that stored
// link in the browser only while it still passes them.

import AppKit
import Darwin
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

/// DocsInbox (SlackMeKit Contracts/Hub.swift), mirrored: what the save tool accepts.
enum DocsInboxRules {
  static let maxTextChars = 400_000
  static let maxSourceBytes = 25 << 20
  static let sourceExts: Set<String> = ["md", "markdown", "txt", "pdf", "docx", "rtf", "html", "htm"]
  /// A file bigger than this is not even read.
  static let maxReadBytes = 100 << 20
  static func validID(_ id: String) -> Bool { id.range(of: #"^[0-9]{8}-[0-9]{6}-[0-9a-f]{6}$"#, options: .regularExpression) != nil }
}

/// doc-import-link's URL rules (agent L's save op, PLAN §9–10), mirrored so a link is checked before it is sent: a Notion
/// or Confluence page only (Google Docs and Drive wait for that connector, any other site is not taken now), https only,
/// no user or password, no IP-literal host, no localhost / .local / single-label name, port 443 or none. Never stricter
/// than the bot: its answer is shown as it comes. Parsed by hand, the same on every macOS: scheme, then the authority up
/// to the first / ? #.
enum LinkRules {
  enum Source: Equatable { case notion, confluence }
  enum Check: Equatable {
    /// The host in lower case without a trailing dot, and what the bot reads it with.
    case ok(host: String, source: Source)
    case refused(String)
  }
  static let google = "Google Drive 커넥터를 claude.ai에서 연결해야 해요"
  static let unsupported = "지금은 Notion·Confluence 링크만 가져올 수 있어요"

  /// The link as sent (trimmed): where it is read from, or why it cannot be sent.
  static func check(_ raw: String) -> Check {
    let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.isEmpty { return .refused("링크를 넣어 주세요") }
    let format = Check.refused("링크 형식이 아니에요 · https://로 시작하는 주소를 넣어 주세요")
    // No whitespace, control or format character anywhere, and no backslash (browsers read it as "/").
    guard let sep = s.range(of: "://"),
      !s.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) || $0 == "\\" })
    else { return format }
    guard s[..<sep.lowerBound].lowercased() == "https" else { return .refused("https 링크만 넣을 수 있어요") }
    let rest = s[sep.upperBound...]
    let end = rest.firstIndex { "/?#".contains($0) } ?? rest.endIndex
    let authority = rest[..<end]
    let path = rest[end...].prefix { $0 != "?" && $0 != "#" }
    if authority.contains("@") { return .refused("아이디나 비밀번호가 든 링크는 넣을 수 없어요") }
    let ip = Check.refused("IP 주소로 된 링크는 넣을 수 없어요")
    if authority.hasPrefix("[") { return ip }
    var host = authority.lowercased(), port = ""
    if let c = host.lastIndex(of: ":") {
      port = String(host[host.index(after: c)...])
      host = String(host[..<c])
    }
    if host.hasSuffix(".") { host.removeLast() }
    if host.isEmpty { return format }
    if host.contains(":") || host.contains("]") { return ip }
    // A last label that is a number (decimal or 0x…) makes the host an IPv4 address: 127.1, 0x7f.0.0.1, 2130706433.
    if let last = host.split(separator: ".", omittingEmptySubsequences: false).last,
      String(last).range(of: "^([0-9]+|0x[0-9a-f]*)$", options: .regularExpression) != nil
    {
      return ip
    }
    if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local") || !host.contains(".") {
      return .refused("localhost · .local · 점 없는 이름 같은 내부 주소는 넣을 수 없어요")
    }
    if !port.isEmpty && !(port.allSatisfy { ("0"..."9").contains($0) } && Int(port) == 443) { return .refused("443 말고 다른 포트는 넣을 수 없어요") }
    if host == "docs.google.com" || host == "drive.google.com" { return .refused(google) }
    if host == "notion.so" || host.hasSuffix(".notion.so") || host.hasSuffix(".notion.site") { return .ok(host: host, source: .notion) }
    if host.hasSuffix(".atlassian.net") && (path == "/wiki" || path.hasPrefix("/wiki/")) { return .ok(host: host, source: .confluence) }
    return .refused(unsupported)
  }

  /// The line under the link field: what reads it, or why it cannot be sent (.warn).
  static func hint(_ raw: String) -> (String, Level) {
    if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return ("Notion · Confluence 페이지 링크를 넣을 수 있어요", .neutral) }
    switch check(raw) {
    case .refused(let why): return (why, .warn)
    case .ok(_, .notion): return ("Notion 페이지 · claude.ai에 연결한 Notion 커넥터로 읽어 와요", .neutral)
    case .ok(_, .confluence): return ("Confluence 페이지 · claude.ai에 연결한 Atlassian 커넥터로 읽어 와요", .neutral)
    }
  }

  /// A stored link (meta sourceURL) to open in the browser: only while it passes `check`, only https, only to that host.
  static func openable(_ stored: String?) -> URL? {
    guard let s = stored?.trimmingCharacters(in: .whitespacesAndNewlines), case .ok(let host, _) = check(s), let u = URL(string: s),
      u.scheme?.lowercased() == "https", let h = u.host?.lowercased(), (h.hasSuffix(".") ? String(h.dropLast()) : h) == host
    else { return nil }
    return u
  }

  /// "host/path" for a list row: no scheme, query or fragment (they can carry tokens), percent-escapes decoded.
  static func display(_ url: String) -> String {
    var s = url.trimmingCharacters(in: .whitespacesAndNewlines)
    if let r = s.range(of: "://") { s = String(s[r.upperBound...]) }
    s = String(s.prefix { $0 != "?" && $0 != "#" })
    while s.hasSuffix("/") { s.removeLast() }
    return s.removingPercentEncoding ?? s
  }

  /// One http(s) link and nothing else (what the link sheet takes from the clipboard; a refused one shows why at once).
  static func looksLikeLink(_ s: String) -> Bool { s.range(of: #"^https?://\S+$"#, options: [.regularExpression, .caseInsensitive]) != nil }
}

/// One imported document as state/docs/<id>/meta.json describes it (DocMeta), read leniently.
struct DocEntry: Identifiable, Equatable {
  /// The folder's name (what doc-delete takes).
  let id: String
  var title: String
  /// design | meeting | other
  var kind: String
  /// A work-project label or "_team".
  var project: String
  var date: String
  var addedAt: Double?
  var sourceName: String
  /// pending | done | rejected | failed
  var status: String
  /// Relative to the knowledge folder's root: `summaryRoot` (the folder it was written to) when the meta names one, else
  /// the configured folder.
  var summaryFile: String?
  var summaryRoot: String?
  var reason: String?
  /// A link import: the https link the bot reads (nil for files and pasted text, and in metas older than links).
  var sourceURL: String? = nil
  /// The text's length; 0 for a link the bot has not read yet (missing or not a number reads as 0).
  var chars = 0
  /// A link whose page the bot read only in part (meta `truncated: true`).
  var truncated = false

  var isLink: Bool { sourceURL != nil }
  /// A link still waiting for its text: pending, chars 0.
  var fetching: Bool { isLink && status == "pending" && chars == 0 }
  /// The row's state in words: 가져오는 중 while a link is fetched, else as `statusLabel` says.
  var state: (String, Level) { fetching ? ("가져오는 중", .neutral) : DocEntry.statusLabel(status) }
  /// Where a link doc comes from: meta sourceName (the host), else the link's own host.
  var host: String? {
    guard let u = sourceURL else { return nil }
    if !sourceName.isEmpty { return sourceName }
    if case .ok(let h, _) = LinkRules.check(u) { return h }
    return nil
  }

  static let kinds: [(String, String)] = [("design", "설계 문서"), ("meeting", "회의록"), ("other", "자료")]
  static func kindLabel(_ k: String) -> String { kinds.first { $0.0 == k }?.1 ?? "자료" }
  static func projectLabel(_ p: String) -> String { p == Hub.teamLabel ? "팀 공통" : p }
  static func statusLabel(_ s: String) -> (String, Level) {
    switch s {
    case "done": return ("완료", .neutral)
    case "rejected": return ("업무 자료 아님", .warn)
    case "failed": return ("실패", .bad)
    default: return ("요약 중", .neutral)
    }
  }

  static func parse(_ data: Data, folder: String) -> DocEntry? {
    guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
    func str(_ k: String) -> String? { (o[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
    let kind = str("kind").flatMap { k in kinds.contains { $0.0 == k } ? k : nil } ?? "other"
    let status = str("status").flatMap { ["pending", "done", "rejected", "failed"].contains($0) ? $0 : nil } ?? "pending"
    // A link with no title of its own (none given: the bot keeps the host until it has the page's) shows host and path.
    let link = str("sourceURL").map(LinkRules.display).flatMap { $0.isEmpty ? nil : $0 }
    let title = str("title").flatMap { t in link != nil && t == str("sourceName") ? nil : t }
    return DocEntry(
      id: folder, title: title ?? link ?? str("sourceName") ?? folder, kind: kind, project: str("project") ?? Hub.teamLabel, date: str("date") ?? "",
      addedAt: isJSONBool(o["addedAt"]) ? nil : o["addedAt"] as? Double, sourceName: str("sourceName") ?? "", status: status,
      summaryFile: str("summaryFile"), summaryRoot: str("summaryRoot").flatMap { $0.hasPrefix("/") ? Hub.normalize($0) : nil }, reason: str("reason"),
      sourceURL: str("sourceURL"), chars: isJSONBool(o["chars"]) ? 0 : (o["chars"] as? Int) ?? 0,
      truncated: isJSONBool(o["truncated"]) && o["truncated"] as? Bool == true)
  }

  /// state/docs/<id>/meta.json for every folder named like an id, newest first.
  static func list(stateDir: String) -> [DocEntry] {
    let dir = stateDir + "/docs"
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return [] }
    return names.filter(DocsInboxRules.validID).sorted(by: >).compactMap { id in
      (try? Data(contentsOf: URL(fileURLWithPath: "\(dir)/\(id)/meta.json"))).flatMap { parse($0, folder: id) }
    }
  }

  /// A summary inside the knowledge folder, by name (no disk access): `rel` shaped "<label>/docs/<name>.md", its absolute
  /// path under `root`.
  static func summaryPath(root: String, rel: String) -> String? {
    let parts = rel.components(separatedBy: "/")
    guard parts.count == 3, !parts[0].isEmpty, parts[0] != ".", parts[0] != "..", parts[1] == "docs", parts[2].hasSuffix(".md"), parts[2].count > 3,
      !parts[2].hasPrefix(".")
    else { return nil }
    let r = Hub.normalize(root), p = Hub.normalize(r + "/" + rel)
    return p.hasPrefix(r == "/" ? "/" : r + "/") ? p : nil
  }

  /// The summary on disk, to open: its real path (realpath(3)), only inside the folder's real path, only a regular file.
  static func summaryOnDisk(root: String, path: String) -> String? {
    func real(_ p: String) -> String? {
      guard let c = realpath(p, nil) else { return nil }
      defer { free(c) }
      return String(cString: c)
    }
    guard let r = real(root), let p = real(path), p.hasPrefix(r == "/" ? "/" : r + "/") else { return nil }
    var st = Darwin.stat()
    guard stat(p, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
    // Second review N4: a link named <x>.md that resolves to an app or a .command must never be handed to NSWorkspace.
    guard p.lowercased().hasSuffix(".md") else { return nil }
    return p
  }

  /// This install's knowledge folder root (config hub.dir, else the default).
  static var hubRoot: String? { Hub.root(dir: AppConfig.string(["hub", "dir"]) ?? Hub.defaultDir, home: AppPaths.home) }

  /// Where the summary is, by name: under summaryRoot (the folder it was written to) only when that is the configured
  /// folder or one it had before (state/hub.json previousDirs), under the configured folder when the meta names none.
  func summaryLocation(configured: String?, previous: [String]) -> (root: String, path: String)? {
    guard let rel = summaryFile else { return nil }
    let root: String?
    if let r = summaryRoot {
      root = r == configured || previous.contains { $0.hasPrefix("/") && Hub.normalize($0) == r } ? r : nil
    } else {
      root = configured
    }
    guard let root, let path = DocEntry.summaryPath(root: root, rel: rel) else { return nil }
    return (root, path)
  }
}

// MARK: - Text out of a file

enum DocText {
  struct Loaded {
    var text: String
    var ext: String
    /// The original, when it is small enough to keep (≤ 25 MB).
    var source: Data?
    var bytes: Int
  }

  /// The file's text and (when small enough) its bytes, or why not. Blocks: call it off the main thread.
  static func read(_ url: URL) -> Result<Loaded, ReadError> {
    let ext = url.pathExtension.lowercased()
    guard DocsInboxRules.sourceExts.contains(ext) else { return .failure(.init("이 형식은 읽지 못해요 · md, txt, pdf, docx, rtf, html만 돼요")) }
    let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
    guard size <= DocsInboxRules.maxReadBytes else { return .failure(.init("파일이 너무 커요 (100MB까지)")) }
    guard let data = try? Data(contentsOf: url) else { return .failure(.init("파일을 읽지 못했어요")) }
    var text: String?
    switch ext {
    case "md", "markdown", "txt": text = decode(data)
    case "html", "htm": text = decode(data).map(html)
    case "pdf": text = PDFDocument(data: data)?.string
    case "docx": text = try? NSAttributedString(data: data, options: [.documentType: NSAttributedString.DocumentType.officeOpenXML], documentAttributes: nil).string
    case "rtf": text = try? NSAttributedString(data: data, options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil).string
    default: break
    }
    let clean = clean(text ?? "")
    guard !clean.isEmpty else {
      return .failure(.init(ext == "pdf" ? "PDF에서 글자를 찾지 못했어요 · 스캔한 이미지일 수 있어요" : "파일에서 글자를 찾지 못했어요"))
    }
    return .success(Loaded(text: clean, ext: ext, source: data.count <= DocsInboxRules.maxSourceBytes ? data : nil, bytes: data.count))
  }

  struct ReadError: Error {
    let message: String
    init(_ m: String) { message = m }
  }

  /// UTF-8 (a BOM dropped), else what Foundation detects (UTF-16, CP949 and the like).
  static func decode(_ data: Data) -> String? {
    if let s = String(data: data, encoding: .utf8) { return s.hasPrefix("\u{FEFF}") ? String(s.dropFirst()) : s }
    var converted: NSString?
    var lossy: ObjCBool = false
    let cp949 = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.dosKorean.rawValue))
    let enc = NSString.stringEncoding(
      for: data, encodingOptions: [.suggestedEncodingsKey: [String.Encoding.utf16.rawValue, cp949], .allowLossyKey: false],
      convertedString: &converted, usedLossyConversion: &lossy)
    return enc == 0 ? nil : converted as String?
  }

  /// HTML as plain text without any HTML engine: scripts, styles and comments out, block ends as line breaks, tags
  /// dropped, entities decoded.
  static func html(_ s: String) -> String {
    var t = s
    func re(_ pattern: String, _ with: String) {
      t = t.replacingOccurrences(of: pattern, with: with, options: [.regularExpression, .caseInsensitive])
    }
    re("<!--[\\s\\S]*?-->", " ")
    for tag in ["script", "style", "head", "noscript", "template", "svg"] { re("<\(tag)\\b[^>]*>[\\s\\S]*?</\(tag)\\s*>", " ") }
    re("<br\\s*/?>", "\n")
    re("<li\\b[^>]*>", "\n- ")
    re("</(p|div|tr|h[1-6]|blockquote|pre|section|article|header|footer|table|ul|ol|dl|dt|dd)\\s*>", "\n")
    re("<(td|th)\\b[^>]*>", " ")
    re("<[^>]*>", "")
    t = entities(t)
    return t.components(separatedBy: "\n").map { $0.replacingOccurrences(of: "[ \\t\u{00A0}]+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces) }
      .joined(separator: "\n")
  }

  /// &amp; &lt; &gt; &quot; &apos; &#39; &#x27; &nbsp; and a few more; unknown ones stay as they are.
  static func entities(_ s: String) -> String {
    guard s.contains("&") else { return s }
    let named: [String: String] = [
      "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ", "middot": "·", "hellip": "…", "mdash": "—", "ndash": "–",
      "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”", "copy": "©", "reg": "®", "times": "×", "rarr": "→", "larr": "←",
    ]
    guard let rx = try? NSRegularExpression(pattern: "&(#[0-9]{1,7}|#[xX][0-9a-fA-F]{1,6}|[a-zA-Z]{2,8});") else { return s }
    let ns = s as NSString
    var out = "", last = 0
    for m in rx.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
      out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
      let body = ns.substring(with: m.range(at: 1))
      var rep: String?
      if body.hasPrefix("#x") || body.hasPrefix("#X") {
        rep = UInt32(body.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
      } else if body.hasPrefix("#") {
        rep = UInt32(body.dropFirst()).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
      } else {
        rep = named[body]
      }
      out += rep ?? ns.substring(with: m.range)
      last = m.range.location + m.range.length
    }
    return out + ns.substring(from: last)
  }

  /// Line ends as \n, control characters out (tabs kept), at most one blank line in a row, trimmed.
  static func clean(_ s: String) -> String {
    var t = s.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    t = String(t.unicodeScalars.filter { $0 == "\n" || $0 == "\t" || !CharacterSet.controlCharacters.contains($0) }.map(Character.init))
    t = t.replacingOccurrences(of: "[ \\t]+\n", with: "\n", options: .regularExpression)
    t = t.replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
    return t.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

// MARK: - What is sent

struct ImportDraft: Identifiable {
  let id = UUID()
  var title: String
  var kind = "other"
  var project = Hub.teamLabel
  var date = ""
  var sourceName: String
  var text: String
  var sourceExt: String?
  var source: Data?
  /// The file's size (0: pasted or a link).
  var bytes = 0
  /// A link (doc-import-link): `url` is what is sent, the title may stay empty (the bot takes the page's).
  var link = false
  var url = ""
  var pasted: Bool { !link && sourceExt == nil && bytes == 0 }

  static func file(name: String, _ l: DocText.Loaded, projects: [WorkProjects.Project]) -> ImportDraft {
    let name = nfc(name)  // macOS hands file names over decomposed often: 회의 would not be found in them
    var d = ImportDraft(title: (name as NSString).deletingPathExtension, sourceName: name, text: l.text)
    d.sourceExt = l.ext
    d.source = l.source
    d.bytes = l.bytes
    d.kind = guessKind(name)
    d.date = guessDate(name) ?? ""
    if projects.count == 1 { d.project = projects[0].label }
    return d
  }

  static func pasted(_ text: String, projects: [WorkProjects.Project]) -> ImportDraft {
    let first = text.split(separator: "\n").first.map { String($0.trimmingCharacters(in: .whitespaces).prefix(80)) } ?? ""
    var d = ImportDraft(title: first.replacingOccurrences(of: "^#+\\s*", with: "", options: .regularExpression), sourceName: "붙여넣기", text: text)
    d.kind = guessKind(first)
    if projects.count == 1 { d.project = projects[0].label }
    return d
  }

  /// A link sheet: the clipboard's link when it holds one (a refused one shows why at once), its kind guessed from it.
  static func link(_ clipboard: String?, projects: [WorkProjects.Project]) -> ImportDraft {
    var d = ImportDraft(title: "", sourceName: "", text: "")
    d.link = true
    let c = (clipboard ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    if LinkRules.looksLikeLink(c) {
      d.url = c
      d.kind = guessKind(LinkRules.display(c))
    }
    if projects.count == 1 { d.project = projects[0].label }
    return d
  }

  static func guessKind(_ name: String) -> String {
    let n = name.lowercased()
    if ["회의", "meeting", "minutes"].contains(where: n.contains) { return "meeting" }
    if ["설계", "design", "spec", "rfc", "아키텍처", "architecture"].contains(where: n.contains) { return "design" }
    return "other"
  }

  /// 2026-12-16, 2026_12_16, 20261216 in a name → "2026-12-16" (a real day only).
  static func guessDate(_ name: String) -> String? {
    guard let r = name.range(of: "20[0-9]{2}[-_.]?[01][0-9][-_.]?[0-3][0-9]", options: .regularExpression) else { return nil }
    let digits = name[r].filter(\.isNumber)
    let d = "\(digits.prefix(4))-\(digits.dropFirst(4).prefix(2))-\(digits.suffix(2))"
    return validDate(d) ? d : nil
  }

  static func validDate(_ d: String) -> Bool {
    guard d.range(of: "^[0-9]{4}-[0-9]{2}-[0-9]{2}$", options: .regularExpression) != nil else { return false }
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.calendar = Calendar(identifier: .gregorian)
    f.dateFormat = "yyyy-MM-dd"
    f.isLenient = false
    return f.date(from: d).map { f.string(from: $0) == d } ?? false
  }

  /// NFC (PLAN §10, M3): what is checked and sent — title, file name, text — in the composed form, so its length and the
  /// bot's filters see the same characters whatever form they came in (decomposed file names, pasted text).
  static func nfc(_ s: String) -> String { s.precomposedStringWithCanonicalMapping }

  /// Why it cannot be sent yet, or nil.
  func problem(labels: [String]) -> String? {
    if link, case .refused(let why) = LinkRules.check(url) { return why }
    let t = ImportDraft.nfc(title.trimmingCharacters(in: .whitespacesAndNewlines))
    if t.isEmpty && !link { return "제목을 넣어 주세요" }
    if t.utf16.count > 200 || t.contains(where: \.isNewline) { return "제목은 한 줄, 200자 안으로 넣어 주세요" }
    let d = date.trimmingCharacters(in: .whitespaces)
    if !d.isEmpty && !ImportDraft.validDate(d) { return "날짜는 2026-12-16처럼 넣어 주세요" }
    if !(labels + [Hub.teamLabel]).contains(project) { return "프로젝트를 골라 주세요" }
    if link { return nil }
    let body = ImportDraft.nfc(text.trimmingCharacters(in: .whitespacesAndNewlines))
    if body.isEmpty { return "글이 비어 있어요" }
    if body.utf16.count > DocsInboxRules.maxTextChars { return "글이 너무 길어요 (\(body.utf16.count)자 · 40만 자까지)" }
    return nil
  }

  /// The save tool's doc-import request: title, file name and text in NFC; the original only when it is kept (≤ 25 MB, a
  /// known extension). A link's is doc-import-link: the link as checked, kind, project, and the title (NFC) and date only
  /// when given (no text, no file name).
  func request() -> [String: Any] {
    let t = ImportDraft.nfc(title.trimmingCharacters(in: .whitespacesAndNewlines))
    if link {
      var op: [String: Any] = ["kind": "doc-import-link", "url": url.trimmingCharacters(in: .whitespacesAndNewlines), "docKind": kind, "project": project]
      let d = date.trimmingCharacters(in: .whitespaces)
      if !t.isEmpty { op["title"] = t }
      if !d.isEmpty { op["date"] = d }
      return op
    }
    var op: [String: Any] = [
      "kind": "doc-import", "title": t, "docKind": kind, "project": project, "sourceName": ImportDraft.nfc(sourceName),
      "text": ImportDraft.nfc(text.trimmingCharacters(in: .whitespacesAndNewlines)),
    ]
    let d = date.trimmingCharacters(in: .whitespaces)
    if !d.isEmpty { op["date"] = d }
    if let s = source, let e = sourceExt, s.count <= DocsInboxRules.maxSourceBytes, DocsInboxRules.sourceExts.contains(e) {
      op["sourceBase64"] = s.base64EncodedString()
      op["sourceExt"] = e
    }
    return op
  }
}

// MARK: - Model

@MainActor
final class ImportsModel: ObservableObject {
  /// The sheet's draft (nil: no sheet).
  @Published var draft: ImportDraft?
  /// The file being read.
  @Published private(set) var reading: String?
  @Published private(set) var sending = false
  @Published var note: (String, Level)?
  @Published var sheetError: String?
  /// After an import or a delete: the dashboard re-reads state/docs.
  var onChanged: (() -> Void)?

  var available: Bool { AppPaths.engine == .swift }

  func pick() {
    guard available, reading == nil else { return }
    NSApp.activate(ignoringOtherApps: true)
    let panel = NSOpenPanel()
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = false
    panel.allowedContentTypes = DocsInboxRules.sourceExts.compactMap { UTType(filenameExtension: $0) }
    panel.prompt = "넣기"
    panel.message = "설계 문서나 회의록 (md, txt, pdf, docx, rtf, html)"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    load(url)
  }

  /// Reads the file off the main thread, then opens the sheet.
  func load(_ url: URL) {
    guard available, reading == nil, draft == nil else { return }
    reading = url.lastPathComponent
    note = nil
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let r = DocText.read(url)
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          guard let self else { return }
          self.reading = nil
          switch r {
          case .success(let l):
            self.sheetError = nil
            self.draft = ImportDraft.file(name: url.lastPathComponent, l, projects: WorkProjects.current())
          case .failure(let e):
            self.note = ("\(url.lastPathComponent): \(e.message)", .bad)
          }
        }
      }
    }
  }

  /// A sheet with what the clipboard holds as text (or nothing), to paste or type into.
  func paste() {
    guard available, draft == nil else { return }
    sheetError = nil
    draft = ImportDraft.pasted(NSPasteboard.general.string(forType: .string) ?? "", projects: WorkProjects.current())
  }

  /// A sheet for a link: the clipboard's when it holds one, else an empty field to paste or type into.
  func addLink() {
    guard available, reading == nil, draft == nil else { return }
    sheetError = nil
    draft = ImportDraft.link(NSPasteboard.general.string(forType: .string), projects: WorkProjects.current())
  }

  /// The page a link doc came from, in the default browser: the stored link only, only while LinkRules let it (https).
  func openLink(_ e: DocEntry) {
    guard let url = LinkRules.openable(e.sourceURL) else { return note = ("이 링크는 열 수 없어요", .warn) }
    if !NSWorkspace.shared.open(url) { note = ("링크를 열지 못했어요", .warn) }
  }

  func send() {
    guard let d = draft, !sending else { return }
    if let why = d.problem(labels: WorkProjects.current().map(\.label)) { return sheetError = why }
    sending = true
    sheetError = nil
    BotScript.run(d.request()) { [weak self] reply in
      guard let self else { return }
      self.sending = false
      if reply["ok"] as? Bool == true {
        self.draft = nil
        let on = AppConfig.value(["hub", "enabled"]) as? Bool == true
        let what = d.link ? "읽어 와서 요약해요" : "요약해요"
        self.note = (on ? "넣었어요 · 봇이 곧 \(what)" : "넣었어요 · 지식 폴더를 켜면 \(what)", .ok)
        self.onChanged?()
      } else {
        self.sheetError = (reply["error"] as? String) ?? "넣지 못했어요"
      }
    }
  }

  func delete(_ e: DocEntry) {
    NSApp.activate(ignoringOtherApps: true)
    let a = NSAlert()
    a.messageText = "자료를 지울까요?"
    a.informativeText =
      e.isLink ? "‘\(e.title)’에서 읽어 온 글과 요약을 지워요. 링크의 페이지는 그대로예요. 되돌릴 수 없어요." : "‘\(e.title)’의 원본과 요약을 지워요. 되돌릴 수 없어요."
    a.addButton(withTitle: "지우기")
    a.addButton(withTitle: "취소")
    guard a.runModal() == .alertFirstButtonReturn else { return }
    BotScript.run(["kind": "doc-delete", "id": e.id]) { [weak self] reply in
      guard let self else { return }
      if reply["ok"] as? Bool == true {
        self.note = ((reply["removed"] as? [Any])?.isEmpty == true ? "이미 지워져 있었어요" : "지웠어요", .ok)
      } else {
        self.note = ((reply["error"] as? String) ?? "지우지 못했어요", .bad)
      }
      self.onChanged?()
    }
  }

  /// `previous`: state/hub.json previousDirs, the folders a summary written before a move may still be in.
  func open(_ e: DocEntry, previous: [String]) {
    guard let path = summary(e, previous) else { return note = ("요약 파일을 찾지 못했어요", .warn) }
    if !NSWorkspace.shared.open(URL(fileURLWithPath: path)) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
  }

  func reveal(_ e: DocEntry, previous: [String]) {
    guard let path = summary(e, previous) else { return note = ("요약 파일을 찾지 못했어요", .warn) }
    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
  }

  /// By name (DocEntry.summaryLocation), then on disk (a regular file inside the folder's real path).
  private func summary(_ e: DocEntry, _ previous: [String]) -> String? {
    e.summaryLocation(configured: DocEntry.hubRoot, previous: previous).flatMap { DocEntry.summaryOnDisk(root: $0.root, path: $0.path) }
  }
}

// MARK: - Views

/// 문서 › 자료: where to drop or pick a file (or paste text), then every imported document with its state.
struct ImportsPage: View {
  @Environment(\.palette) var p
  @ObservedObject var i: ImportsModel
  @ObservedObject var m: DashboardModel
  var snapshot = false
  @State private var targeted = false

  var body: some View {
    if snapshot {
      // Offscreen: the drop target and the sheet are platform views ImageRenderer cannot draw.
      Color.clear.overlay(alignment: .top) { content.fixedSize(horizontal: false, vertical: true) }.clipped()
    } else {
      ScrollView { content }
        .onDrop(of: [UTType.fileURL], isTargeted: $targeted) { providers in
          guard i.available, let first = providers.first else { return false }
          _ = first.loadObject(ofClass: URL.self) { url, _ in
            guard let url else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { i.load(url) } }
          }
          return true
        }
        .sheet(item: $i.draft) { _ in Themed { ImportSheet(i: i) } }
    }
  }

  var content: some View {
    VStack(alignment: .leading, spacing: 16) {
      if !i.available {
        notice("lock", "Swift 봇에서 쓸 수 있어요 (config/bot-launch.json engine)", nil)
      } else if AppConfig.value(["hub", "enabled"]) as? Bool != true {
        notice("folder.badge.questionmark", "지식 폴더가 꺼져 있어요 · 넣은 자료는 켜면 요약해요", ("설정 열기", { m.settings.section = "hub"; m.page = .settings }))
      }
      dropCard
      listCard
    }
    .padding(24)
    .frame(maxWidth: 860, alignment: .leading)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  func notice(_ icon: String, _ text: String, _ action: (String, () -> Void)?) -> some View {
    HStack(spacing: 8) {
      Image(systemName: icon).font(.system(size: 12)).foregroundStyle(p.mutedFg)
      Text(text).font(TS.caption).foregroundStyle(p.fg)
      Spacer(minLength: 8)
      if let action { TextButton(text: action.0, action: action.1) }
    }
    .padding(.horizontal, 12).padding(.vertical, 8)
    .background(p.muted.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
  }

  var dropCard: some View {
    VStack(spacing: 10) {
      Image(systemName: "tray.and.arrow.down").font(.system(size: 20)).foregroundStyle(targeted ? p.brand : p.mutedFg)
      if let r = i.reading {
        Text("\(r) 읽는 중…").font(TS.body).foregroundStyle(p.mutedFg)
      } else {
        Text("설계 문서나 회의록을 여기에 끌어다 놓아요").font(TS.body).foregroundStyle(p.fg)
        HStack(spacing: 8) {
          TextButton(text: "파일 고르기…", icon: "doc.badge.plus") { i.pick() }
          TextButton(text: "글 붙여넣기", icon: "doc.on.clipboard") { i.paste() }
          TextButton(text: "링크 넣기", icon: "link") { i.addLink() }
        }
        .disabled(!i.available).opacity(i.available ? 1 : 0.4)
      }
      Text("md · txt · pdf · docx · rtf · html · Notion · Confluence 링크 · 봇이 요약해서 프로젝트 폴더에 넣어요 · 원본은 이 맥의 state/docs에만 남아요")
        .font(TS.caption).foregroundStyle(p.mutedFg).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
      if let n = i.note {
        Text(n.0).font(TS.caption).foregroundStyle(p.attention(n.1) ?? p.mutedFg).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
      }
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 22).padding(.horizontal, 16)
    .background(targeted ? p.brand.opacity(0.06) : p.surface, in: RoundedRectangle(cornerRadius: 8))
    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(targeted ? p.brand : p.surfaceBorder, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
  }

  var listCard: some View {
    let docs = m.files.docs
    return Card {
      VStack(alignment: .leading, spacing: 0) {
        CardHeader(title: "넣은 자료", count: "\(docs.count)").padding(.horizontal, 16).padding(.top, 16).padding(.bottom, 12)
        Hairline()
        if docs.isEmpty {
          Text("아직 없어요").font(TS.label).foregroundStyle(p.mutedFg).frame(maxWidth: .infinity).padding(24)
        }
        ForEach(Array(docs.enumerated()), id: \.element.id) { n, e in
          if n > 0 { Hairline() }
          row(e)
        }
      }
      .padding(.bottom, 4)
    }
  }

  func row(_ e: DocEntry) -> some View {
    let st = e.state
    let previous = m.files.hub?.previousDirs ?? []
    let summary = e.status == "done" ? e.summaryLocation(configured: DocEntry.hubRoot, previous: previous) : nil
    let link = LinkRules.openable(e.sourceURL)
    return HStack(alignment: .center, spacing: 12) {
      VStack(alignment: .leading, spacing: 3) {
        Text(e.title).font(TS.bodyMedium).foregroundStyle(p.fg).lineLimit(1).truncationMode(.tail)
        HStack(spacing: 4) {
          if e.isLink { Image(systemName: "link").font(.system(size: 10, weight: .medium)) }
          Text([e.isLink ? e.host ?? "링크" : "", DocEntry.kindLabel(e.kind), DocEntry.projectLabel(e.project), e.date].filter { !$0.isEmpty }.joined(separator: " · "))
            .lineLimit(1)
        }
        .font(TS.caption).foregroundStyle(p.mutedFg)
        if e.isLink && e.truncated { Text("일부만 가져왔어요").font(TS.caption).foregroundStyle(p.mutedFg) }
        if let r = e.reason, e.status == "rejected" || e.status == "failed" {
          Text(r).font(TS.caption).foregroundStyle(p.mutedFg).lineLimit(2).fixedSize(horizontal: false, vertical: true)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      StatusText(text: st.0, level: st.1)
      if summary != nil { TextButton(text: "요약 열기", icon: "doc.text") { i.open(e, previous: previous) } }
      if link != nil { IconButton(icon: "arrow.up.right.square", help: "원본 링크 열기 (브라우저)") { i.openLink(e) } }
      IconButton(icon: "trash", help: e.isLink ? "지우기 (읽어 온 글과 요약)" : "지우기 (원본과 요약)") { i.delete(e) }.disabled(!i.available)
    }
    .padding(.horizontal, 16).padding(.vertical, 10)
    .contextMenu {
      if summary != nil {
        Button("요약 열기") { i.open(e, previous: previous) }
        Button("Finder에서 보기") { i.reveal(e, previous: previous) }
      }
      if link != nil { Button("원본 링크 열기") { i.openLink(e) } }
      Button("지우기…") { i.delete(e) }
    }
  }
}

/// The sheet before doc-import: title, kind, project (work projects + 팀 공통), date; pasted text is typed here. For a link
/// (doc-import-link): the link with its live check first, and the title is optional.
struct ImportSheet: View {
  @Environment(\.palette) var p
  @ObservedObject var i: ImportsModel

  func bind<T>(_ kp: WritableKeyPath<ImportDraft, T>, _ fallback: T) -> Binding<T> {
    Binding(get: { i.draft?[keyPath: kp] ?? fallback }, set: { i.draft?[keyPath: kp] = $0 })
  }

  var body: some View {
    let d = i.draft
    let projects = WorkProjects.current()
    let cur = d?.project ?? Hub.teamLabel
    let link = d?.link == true
    VStack(alignment: .leading, spacing: 14) {
      Text("자료 넣기").font(.system(size: 16, weight: .semibold)).foregroundStyle(p.fg)
      Text(source(d)).font(TS.caption).foregroundStyle(p.mutedFg).fixedSize(horizontal: false, vertical: true)
      if link {
        field("링크") {
          // A changed link drops the last refusal: the hint below speaks for the new one.
          let url = Binding(get: { i.draft?.url ?? "" }, set: { v in if v != i.draft?.url { i.draft?.url = v; i.sheetError = nil } })
          SetupField(text: url, placeholder: "https://www.notion.so/…", mono: true)
          hint(LinkRules.hint(d?.url ?? ""))
        }
      }
      field(link ? "제목 (선택)" : "제목") { SetupField(text: bind(\.title, ""), placeholder: link ? "비우면 페이지 제목을 써요" : "예: 결제 모듈 설계") }
      field("종류") { Seg(items: DocEntry.kinds, selection: bind(\.kind, "other")) }
      field("프로젝트") {
        MenuButton(
          icon: "folder", title: DocEntry.projectLabel(cur),
          options: projects.map { pr in (pr.label, pr.label == cur, { i.draft?.project = pr.label }) } + [("팀 공통", cur == Hub.teamLabel, { i.draft?.project = Hub.teamLabel })])
      }
      if projects.isEmpty {
        Text("작업 프로젝트가 아직 없어요 · 설정 › 작업 기록에서 넣으면 프로젝트별로 정리해요").font(TS.caption).foregroundStyle(p.mutedFg)
      }
      field("날짜 (선택)") { SetupField(text: bind(\.date, ""), placeholder: "YYYY-MM-DD · 비우면 오늘", mono: true).frame(width: 200) }
      if d?.pasted == true {
        field("글") {
          CodeEditor(text: bind(\.text, ""), editable: true, inset: NSSize(width: 8, height: 8))
            .frame(height: 200)
            .background(p.canvas, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(p.surfaceBorder, lineWidth: 1))
        }
      }
      Text("업무 자료가 아니면 봇이 정리하지 않아요 · 답변 모델은 요약만 읽어요 · 요약은 허용된 채널의 누구나 답변으로 볼 수 있으니 접근이 좁은 문서·페이지는 넣지 마세요").font(TS.caption).foregroundStyle(p.faint).fixedSize(horizontal: false, vertical: true)
      HStack(spacing: 10) {
        if let e = i.sheetError {
          Image(systemName: "exclamationmark.circle").font(.system(size: 12)).foregroundStyle(p.destructive)
          Text(e).font(TS.caption).foregroundStyle(p.destructive).fixedSize(horizontal: false, vertical: true)
        }
        Spacer(minLength: 8)
        TextButton(text: "취소") { i.draft = nil }.disabled(i.sending)
        PrimaryButton(text: i.sending ? "넣는 중…" : "넣기", disabled: i.sending) { i.send() }
      }
    }
    .padding(24)
    .frame(width: 560)
    .background(p.surface)
  }

  func source(_ d: ImportDraft?) -> String {
    guard let d else { return "" }
    if d.link { return "Notion · Confluence 페이지 · 봇이 claude.ai 커넥터로 읽어 와서 요약해요 · 읽어 온 글은 이 맥의 state/docs에만 둬요" }
    if d.pasted { return "붙여넣은 글 · 원본 파일 없이 글만 보내요" }
    let size = ByteCountFormatter.string(fromByteCount: Int64(d.bytes), countStyle: .file)
    let kept = d.source != nil ? "원본은 이 맥의 state/docs에만 둬요" : "원본은 25MB가 넘어 글만 보내요"
    return "\(d.sourceName) · \(size) · \(d.text.count)자 · \(kept)"
  }

  func field<C: View>(_ label: String, @ViewBuilder _ c: () -> C) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(label).font(TS.captionMedium).foregroundStyle(p.mutedFg)
      c()
    }
  }

  /// Under the link field, live: what reads it, or why it cannot be sent (the bot's answer still decides).
  func hint(_ h: (String, Level)) -> some View {
    let color = p.attention(h.1) ?? p.mutedFg
    return HStack(alignment: .firstTextBaseline, spacing: 6) {
      Image(systemName: h.1 == .neutral ? "link" : "exclamationmark.circle").font(.system(size: 11))
      Text(h.0).font(TS.caption).fixedSize(horizontal: false, vertical: true)
    }
    .foregroundStyle(color)
  }
}

#if SLACKME_SELFTEST
// MARK: - Selftest

/// meta.json, text extraction (html without an engine, entities, line ends), the request and its checks (made-up data).
func importsSelftest(_ check: (String, Bool) -> Void) {
  let done = DocEntry.parse(
    Data(#"{"v":1,"id":"20261216-131500-abcdef","title":"설계 FAKE","kind":"design","project":"w-b","date":"2026-12-16","addedAt":1,"sourceName":"a.pdf","sourceExt":"pdf","chars":3,"status":"done","summaryFile":"w-b/docs/2026-12-16-fake.md","updatedAt":2,"later":"x"}"#.utf8),
    folder: "20261216-131500-abcdef")
  check("doc meta: a finished one (kind, project, date, status, summary), unknown keys ignored",
    done?.title == "설계 FAKE" && done?.kind == "design" && done?.project == "w-b" && done?.summaryFile == "w-b/docs/2026-12-16-fake.md"
      && done?.summaryRoot == nil && done.map { DocEntry.statusLabel($0.status).0 } == "완료" && done.map { DocEntry.kindLabel($0.kind) } == "설계 문서")
  let moved = DocEntry.parse(
    Data(#"{"title":"T","status":"done","summaryFile":"w-b/docs/a.md","summaryRoot":"/Users/x/K-old/","attempts":2}"#.utf8), folder: "20261216-131500-abcdef")
  let relRoot = DocEntry.parse(Data(#"{"title":"T","status":"done","summaryFile":"a.md","summaryRoot":"K"}"#.utf8), folder: "20261216-131500-abcdef")
  check("doc meta (D's extra keys): the summary opens under summaryRoot when given (absolute only), attempts ignored",
    moved?.summaryRoot == "/Users/x/K-old" && moved?.summaryLocation(configured: "/Users/x/K", previous: ["/Users/x/K-old/"])?.path == "/Users/x/K-old/w-b/docs/a.md"
      && relRoot?.summaryRoot == nil)
  check("summary open (review L2): summaryRoot only when it is the configured folder or an earlier one (hub.json previousDirs)",
    moved?.summaryLocation(configured: "/Users/x/K", previous: []) == nil && moved?.summaryLocation(configured: "/Users/x/K", previous: ["K-old"]) == nil
      && moved?.summaryLocation(configured: "/Users/x/K-old", previous: [])?.root == "/Users/x/K-old"
      && done?.summaryLocation(configured: "/Users/x/K", previous: [])?.path == "/Users/x/K/w-b/docs/2026-12-16-fake.md")
  let odd = DocEntry.parse(Data(#"{"title":"","kind":"poster","project":"_team","status":"later","reason":"x","sourceName":"memo.txt"}"#.utf8), folder: "20261216-000000-000000")
  check("doc meta: unknown kind and status read as 자료 / 요약 중, an empty title falls back to the file name, _team is 팀 공통",
    odd?.kind == "other" && odd?.status == "pending" && odd?.title == "memo.txt" && odd.map { DocEntry.projectLabel($0.project) } == "팀 공통")
  check("doc meta: statuses in words", ["pending", "done", "rejected", "failed"].map { DocEntry.statusLabel($0).0 } == ["요약 중", "완료", "업무 자료 아님", "실패"]
    && DocEntry.statusLabel("rejected").1 == .warn && DocEntry.statusLabel("failed").1 == .bad)
  check("doc meta: not an object is no entry", DocEntry.parse(Data("[1]".utf8), folder: "x") == nil)
  // Link docs (doc-import-link, PLAN §9): the same meta plus sourceURL; chars 0 until the bot has read the page.
  let oldPending = DocEntry.parse(Data(#"{"title":"T","status":"pending","sourceName":"a.md"}"#.utf8), folder: "20261216-131500-abcdef")
  check("old meta without sourceURL: a file doc as before (no link, chars read, 완료 / 요약 중)",
    done?.sourceURL == nil && done?.isLink == false && done?.chars == 3 && done?.state.0 == "완료" && done?.host == nil
      && oldPending?.isLink == false && oldPending?.fetching == false && oldPending?.chars == 0 && oldPending?.state.0 == "요약 중")
  func linkMeta(_ more: String) -> DocEntry? {
    DocEntry.parse(
      Data(#"{"v":1,"id":"20261216-140000-0a0b0c","kind":"design","project":"w-b","date":"2026-12-16","addedAt":1,"sourceName":"www.notion.so","sourceURL":"https://www.notion.so/acme/Payment-design-0123?pvs=4#h",\#(more)}"#.utf8),
      folder: "20261216-140000-0a0b0c")
  }
  let fetching = linkMeta(#""title":"","chars":0,"status":"pending""#)
  check("link doc: 가져오는 중 until the bot has the text, its host, host/path as the title until the page's",
    fetching?.isLink == true && fetching?.fetching == true && fetching.map { $0.state.0 == "가져오는 중" && $0.state.1 == .neutral } == true
      && fetching?.host == "www.notion.so" && fetching?.title == "www.notion.so/acme/Payment-design-0123")
  let fetched = linkMeta(#""title":"결제 설계 FAKE","chars":1200,"status":"pending""#)
  check("link doc: 요약 중 once read (with the page's title), then 완료 / 업무 자료 아님 as for files",
    fetched?.fetching == false && fetched?.state.0 == "요약 중" && fetched?.title == "결제 설계 FAKE"
      && linkMeta(#""title":"T","chars":1200,"status":"done","summaryFile":"w-b/docs/a.md""#)?.state.0 == "완료"
      && linkMeta(#""title":"T","chars":1200,"status":"rejected","reason":"업무 자료로 보이지 않아요""#)?.state.0 == "업무 자료 아님")
  let failed = DocEntry.parse(
    Data(#"{"title":"","sourceName":"","sourceURL":"https://acme.atlassian.net/wiki/spaces/ENG/pages/1","chars":0,"status":"failed","reason":"Confluence 페이지를 읽지 못했어요 FAKE"}"#.utf8),
    folder: "20261216-140000-0a0b0d")
  check("link doc: a failed read is 실패 with its reason (not 가져오는 중), the host from the link when sourceName is empty",
    failed?.fetching == false && failed.map { $0.state.0 == "실패" && $0.state.1 == .bad } == true && failed?.reason == "Confluence 페이지를 읽지 못했어요 FAKE"
      && failed?.host == "acme.atlassian.net")
  check("link doc: chars missing, a string or true read as 0",
    linkMeta(#""title":"T","status":"pending""#)?.fetching == true && linkMeta(#""title":"T","chars":"12","status":"pending""#)?.chars == 0
      && linkMeta(#""title":"T","chars":true,"status":"pending""#)?.chars == 0)
  check("link doc: the bot's stand-in title (the host) shows as host/path; truncated: true (only that) marks a page read in part",
    linkMeta(#""title":"www.notion.so","chars":0,"status":"pending""#)?.title == "www.notion.so/acme/Payment-design-0123"
      && linkMeta(#""title":"T","chars":1200,"status":"done","truncated":true"#)?.truncated == true
      && linkMeta(#""title":"T","chars":1200,"status":"done","truncated":1"#)?.truncated == false
      && linkMeta(#""title":"T","chars":1200,"status":"done""#)?.truncated == false && done?.truncated == false)
  let tmp = NSTemporaryDirectory() + "slackme-selftest-docs-\(getpid())"
  defer { try? FileManager.default.removeItem(atPath: tmp) }
  for (id, title) in [("20261215-090000-aaaaaa", "older"), ("20261216-090000-bbbbbb", "newer"), ("../escape", "no"), ("notes", "no")] {
    try? FileManager.default.createDirectory(atPath: "\(tmp)/docs/\(id)", withIntermediateDirectories: true)
    try? Data(#"{"title":"\#(title)","status":"pending"}"#.utf8).write(to: URL(fileURLWithPath: "\(tmp)/docs/\(id)/meta.json"))
  }
  check("doc list: only folders named like an id, newest first", DocEntry.list(stateDir: tmp).map(\.title) == ["newer", "older"])
  try? FileManager.default.createDirectory(atPath: "\(tmp)/docs/20261216-100000-cccccc", withIntermediateDirectories: true)
  try? Data(#"{"title":"acme.notion.site","status":"pending","sourceName":"acme.notion.site","sourceURL":"https://acme.notion.site/Plan-0123","chars":0}"#.utf8)
    .write(to: URL(fileURLWithPath: "\(tmp)/docs/20261216-100000-cccccc/meta.json"))
  check("doc list: a link doc in state/docs reads as 가져오는 중, host/path for a title that is only the host",
    DocEntry.list(stateDir: tmp).first.map { $0.isLink && $0.state.0 == "가져오는 중" && $0.title == "acme.notion.site/Plan-0123" && $0.host == "acme.notion.site" }
      == true)
  check("doc summary: <label>/docs/<name>.md inside the knowledge folder only",
    DocEntry.summaryPath(root: "/Users/x/K", rel: "w-b/docs/a.md") == "/Users/x/K/w-b/docs/a.md" && DocEntry.summaryPath(root: "/Users/x/K", rel: "../x.md") == nil
      && DocEntry.summaryPath(root: "/Users/x/K", rel: "/etc/x") == nil && DocEntry.summaryPath(root: "/Users/x/K", rel: "a/../../K2/x.md") == nil
      && DocEntry.summaryPath(root: "/Users/x/K", rel: "w-b/notes/a.md") == nil && DocEntry.summaryPath(root: "/Users/x/K", rel: "w-b/docs/a.txt") == nil
      && DocEntry.summaryPath(root: "/Users/x/K", rel: "../docs/a.md") == nil && DocEntry.summaryPath(root: "/Users/x/K", rel: "w-b/docs/sub/a.md") == nil
      && DocEntry.summaryPath(root: "/Users/x/K", rel: "w-b/docs/.md") == nil && DocEntry.summaryPath(root: "/Users/x/K", rel: "INDEX.md") == nil)
  let sroot = tmp + "/K"
  try? FileManager.default.createDirectory(atPath: sroot + "/w-b/docs/c.md", withIntermediateDirectories: true)
  try? Data("# FAKE\n".utf8).write(to: URL(fileURLWithPath: sroot + "/w-b/docs/a.md"))
  try? Data("outside FAKE".utf8).write(to: URL(fileURLWithPath: tmp + "/outside.md"))
  try? FileManager.default.createSymbolicLink(atPath: sroot + "/w-b/docs/b.md", withDestinationPath: tmp + "/outside.md")
  let realA = DocEntry.summaryOnDisk(root: sroot, path: sroot + "/w-b/docs/a.md")
  check("summary open (review L2): by real path inside the folder's real path, a regular file only (no link out, folder, missing file)",
    realA?.hasPrefix("/private/") == true && realA?.hasSuffix("/K/w-b/docs/a.md") == true
      && DocEntry.summaryOnDisk(root: sroot, path: sroot + "/w-b/docs/b.md") == nil && DocEntry.summaryOnDisk(root: sroot, path: sroot + "/w-b/docs/c.md") == nil
      && DocEntry.summaryOnDisk(root: sroot, path: sroot + "/w-b/docs/d.md") == nil)
  check("doc ids: DocsInbox's pattern", DocsInboxRules.validID("20261216-131500-abcdef") && !DocsInboxRules.validID("../x") && !DocsInboxRules.validID("20261216-131500-ABCDEF"))

  let html = DocText.html("<html><head><title>T</title><style>p{color:red}</style></head><body><h1>제목</h1><p>a &amp; b<br>c&nbsp;d &#xAC00;&#44032;</p><script>alert(1)</script><!-- note --><ul><li>one</li><li>two</li></ul><img src=\"https://example.com/x.png\"></body></html>")
  let clean = DocText.clean(html)
  check("html as text: no engine, scripts/styles/comments/images out, blocks as lines, entities decoded",
    clean == "제목\na & b\nc d 가가\n\n- one\n- two" && !clean.contains("alert") && !clean.contains("color") && !clean.contains("example.com"))
  check("text clean-up: CRLF, control characters, blank runs", DocText.clean("a\r\n\r\n\r\n\r\nb\u{0}\u{7}\tc  \r\n") == "a\n\nb\tc")
  check("text decode: UTF-8 with a BOM, UTF-16", DocText.decode(Data([0xEF, 0xBB, 0xBF] + Array("가a".utf8))) == "가a"
    && DocText.decode("가a".data(using: .utf16)!) == "가a")

  let file = DocText.Loaded(text: "본문", ext: "pdf", source: Data([1, 2, 3]), bytes: 3)
  var d = ImportDraft.file(name: "2026-12-03 회의록.pdf", file, projects: [.init(label: "w-b", root: "/Users/x/w/b")])
  check("import draft from a file: title from the name, a meeting by its name, its date, the only project",
    d.title == "2026-12-03 회의록" && d.kind == "meeting" && d.date == "2026-12-03" && d.project == "w-b" && !d.pasted)
  let req = d.request()
  check("doc-import request: every field, the original as base64 with its extension",
    req["kind"] as? String == "doc-import" && req["docKind"] as? String == "meeting" && req["project"] as? String == "w-b" && req["date"] as? String == "2026-12-03"
      && req["sourceName"] as? String == "2026-12-03 회의록.pdf" && req["text"] as? String == "본문" && req["sourceBase64"] as? String == "AQID"
      && req["sourceExt"] as? String == "pdf" && req["title"] as? String == "2026-12-03 회의록")
  d.source = nil
  d.date = ""
  check("doc-import request: no original over 25 MB, no date when empty", d.request()["sourceBase64"] == nil && d.request()["sourceExt"] == nil && d.request()["date"] == nil)
  let pasted = ImportDraft.pasted("# 결제 설계 FAKE\n본문", projects: [])
  check("import draft from pasted text: title from its first line, no original, 팀 공통",
    pasted.pasted && pasted.title == "결제 설계 FAKE" && pasted.kind == "design" && pasted.project == "_team" && pasted.request()["sourceExt"] == nil
      && pasted.request()["sourceName"] as? String == "붙여넣기")
  var bad = pasted
  bad.date = "2026-02-30"
  check("import checks: title, date, project, empty and too long text",
    bad.problem(labels: []) == "날짜는 2026-12-16처럼 넣어 주세요" && { var x = pasted; x.title = " "; return x.problem(labels: []) }() == "제목을 넣어 주세요"
      && { var x = pasted; x.project = "gone"; return x.problem(labels: ["w-b"]) }() == "프로젝트를 골라 주세요"
      && { var x = pasted; x.text = "\n "; return x.problem(labels: []) }() == "글이 비어 있어요"
      && { var x = pasted; x.text = String(repeating: "가", count: 400_001); return x.problem(labels: []) }()?.hasPrefix("글이 너무 길어요") == true
      && pasted.problem(labels: []) == nil)
  check("import guesses: dates in names, kinds", ImportDraft.guessDate("notes_20261216.txt") == "2026-12-16" && ImportDraft.guessDate("v2026-13-01") == nil
    && ImportDraft.guessKind("API spec") == "design" && ImportDraft.guessKind("메모") == "other")

  // Link rules (doc-import-link): what the bot takes and refuses, checked before sending.
  func refusal(_ s: String) -> String? { if case .refused(let why) = LinkRules.check(s) { return why } else { return nil } }
  let ip = "IP 주소로 된 링크는 넣을 수 없어요", inner = "localhost · .local · 점 없는 이름 같은 내부 주소는 넣을 수 없어요"
  let who = "아이디나 비밀번호가 든 링크는 넣을 수 없어요", port = "443 말고 다른 포트는 넣을 수 없어요", https = "https 링크만 넣을 수 있어요"
  let format = "링크 형식이 아니에요 · https://로 시작하는 주소를 넣어 주세요"
  check("link: Notion and Confluence pages, each read with its connector",
    LinkRules.check("https://www.notion.so/acme/Payment-design-0123456789abcdef") == .ok(host: "www.notion.so", source: .notion)
      && LinkRules.check("https://acme.notion.site/Weekly-meeting-0123") == .ok(host: "acme.notion.site", source: .notion)
      && LinkRules.check("  https://notion.so/0123  ") == .ok(host: "notion.so", source: .notion)
      && LinkRules.check("https://acme.atlassian.net/wiki/spaces/ENG/pages/123456/Payment+Design") == .ok(host: "acme.atlassian.net", source: .confluence))
  check("link: an explicit :443, upper case and a trailing dot are fine",
    LinkRules.check("https://www.notion.so:443/a") == .ok(host: "www.notion.so", source: .notion)
      && LinkRules.check("HTTPS://WWW.Notion.SO/x") == .ok(host: "www.notion.so", source: .notion)
      && LinkRules.check("https://acme.atlassian.net./wiki/x") == .ok(host: "acme.atlassian.net", source: .confluence))
  check("link refused: any other https page, Jira too (PLAN §10: Notion and Confluence only), word for word",
    refusal("https://example.com/docs/a?x=1#y") == "지금은 Notion·Confluence 링크만 가져올 수 있어요" && refusal("https://acme.atlassian.net/browse/ENG-1") == LinkRules.unsupported
      && refusal("https://notion.so.example.com/x") == LinkRules.unsupported)
  check("link refused: not https", refusal("http://example.com/a") == https && refusal("ftp://example.com/a") == https && refusal("file:///etc/hosts") == https)
  check("link refused: IP v4 (short and hex forms too) and v6",
    refusal("https://127.0.0.1/") == ip && refusal("https://203.0.113.5:443/x") == ip && refusal("https://127.1/") == ip && refusal("https://0x7f.0.0.1/") == ip
      && refusal("https://2130706433/") == ip && refusal("https://10.0.0.1./") == ip && refusal("https://[::1]/") == ip && refusal("https://[::1]:443/") == ip
      && refusal("https://[2001:db8::1]/x") == ip)
  check("link refused: localhost, .local, single-label names",
    refusal("https://localhost/x") == inner && refusal("https://localhost./x") == inner && refusal("https://LOCALHOST:443/") == inner
      && refusal("https://api.localhost/") == inner && refusal("https://printer.local/") == inner && refusal("https://intranet/wiki") == inner
      && refusal("https://localhost:3000/") == inner)
  check("link refused: a user or password in it (a user alone too), a port other than 443",
    refusal("https://user:pw@example.com/") == who && refusal("https://user@example.com/") == who && refusal("https://notion.so@203.0.113.5/") == who
      && refusal("https://example.com:8443/") == port && refusal("https://example.com:80/") == port && refusal("https://example.com:44a/") == port)
  check("link refused: Google Docs and Drive, word for word",
    refusal("https://docs.google.com/document/d/FAKE/edit") == "Google Drive 커넥터를 claude.ai에서 연결해야 해요"
      && refusal("https://drive.google.com/file/d/FAKE/view") == LinkRules.google)
  check("link refused: empty, no scheme, not a link, a space or a backslash inside",
    refusal(" \n") == "링크를 넣어 주세요" && refusal("www.notion.so/x") == format && refusal("javascript:alert(1)") == format
      && refusal("https://exa mple.com/") == format && refusal("https:///x") == format && refusal("https://evil.example\\.notion.so/x") == format)
  check("link hint: what reads it, or why not (a warning)",
    LinkRules.hint("https://www.notion.so/x").0.contains("Notion 커넥터") && LinkRules.hint("https://acme.atlassian.net/wiki/x").0.contains("Atlassian 커넥터")
      && LinkRules.hint("https://example.com/a").0 == LinkRules.unsupported && LinkRules.hint("https://example.com/a").1 == .warn && LinkRules.hint("").1 == .neutral
      && LinkRules.hint("https://docs.google.com/d/FAKE").0 == LinkRules.google && LinkRules.hint("https://docs.google.com/d/FAKE").1 == .warn)
  check("link open: only a stored https link that passes the rules, to its own host",
    LinkRules.openable("https://www.notion.so/acme/x")?.absoluteString == "https://www.notion.so/acme/x" && LinkRules.openable(nil) == nil
      && LinkRules.openable("http://example.com/") == nil && LinkRules.openable("javascript:alert(1)") == nil && LinkRules.openable("file:///etc/hosts") == nil
      && LinkRules.openable("https://user@example.com/") == nil && LinkRules.openable("https://127.0.0.1/") == nil && LinkRules.openable("https://localhost/") == nil
      && LinkRules.openable("https://example.com/a") == nil)
  check("link shown as host/path: no scheme, query or fragment, escapes decoded",
    LinkRules.display("https://www.notion.so/acme/x-0123?pvs=4&t=FAKE#h") == "www.notion.so/acme/x-0123" && LinkRules.display("https://example.com/") == "example.com"
      && LinkRules.display("https://example.com/%ED%9A%8C%EC%9D%98%EB%A1%9D") == "example.com/회의록")

  var ld = ImportDraft.link("https://www.notion.so/acme/Weekly-meeting-0123", projects: [.init(label: "w-b", root: "/Users/x/w/b")])
  check("link draft: the clipboard's link, a meeting by its name, the only project, no title, not pasted text",
    ld.link && !ld.pasted && ld.url == "https://www.notion.so/acme/Weekly-meeting-0123" && ld.kind == "meeting" && ld.project == "w-b" && ld.title.isEmpty
      && ImportDraft.link("메모 FAKE", projects: []).url.isEmpty && ImportDraft.link("http://example.com/a", projects: []).url == "http://example.com/a"
      && ImportDraft.link(nil, projects: []).project == "_team")
  let lreq = ld.request()
  check("doc-import-link request: url, kind, project only (no title or date when empty, no text, no file name), JSON-ready",
    Set(lreq.keys) == ["kind", "url", "docKind", "project"] && lreq["kind"] as? String == "doc-import-link"
      && lreq["url"] as? String == "https://www.notion.so/acme/Weekly-meeting-0123" && lreq["docKind"] as? String == "meeting" && lreq["project"] as? String == "w-b"
      && JSONSerialization.isValidJSONObject(lreq))
  ld.title = " 주간 회의 FAKE "
  ld.date = "2026-12-16"
  ld.url = "  https://acme.atlassian.net/wiki/spaces/ENG/pages/1  "
  let lreq2 = ld.request()
  check("doc-import-link request: a given title and date, the link trimmed",
    Set(lreq2.keys) == ["kind", "url", "docKind", "project", "title", "date"] && lreq2["title"] as? String == "주간 회의 FAKE"
      && lreq2["date"] as? String == "2026-12-16" && lreq2["url"] as? String == "https://acme.atlassian.net/wiki/spaces/ENG/pages/1")
  check("link checks: the link first (Google and other sites are not sent), no title needed, title, date and project as for files",
    ld.problem(labels: ["w-b"]) == nil && { var x = ld; x.title = ""; return x.problem(labels: ["w-b"]) }() == nil
      && { var x = ld; x.url = "https://docs.google.com/document/d/FAKE"; return x.problem(labels: ["w-b"]) }() == LinkRules.google
      && { var x = ld; x.url = "https://example.com/a"; return x.problem(labels: ["w-b"]) }() == LinkRules.unsupported
      && { var x = ld; x.url = ""; return x.problem(labels: ["w-b"]) }() == "링크를 넣어 주세요"
      && { var x = ld; x.date = "2026-13-01"; return x.problem(labels: ["w-b"]) }() == "날짜는 2026-12-16처럼 넣어 주세요"
      && { var x = ld; x.project = "gone"; return x.problem(labels: ["w-b"]) }() == "프로젝트를 골라 주세요"
      && { var x = ld; x.title = "a\nb"; return x.problem(labels: ["w-b"]) }() == "제목은 한 줄, 200자 안으로 넣어 주세요")

  // NFC (PLAN §10, M3). Swift's == compares canonically, so these compare bytes.
  func bytes(_ v: Any?, _ s: String) -> Bool { (v as? String).map { Array($0.utf8) == Array(s.utf8) } ?? false }
  let nfd = "회의록 FAKE".decomposedStringWithCanonicalMapping
  var nd = ImportDraft.file(name: nfd + ".md", DocText.Loaded(text: "본문 " + nfd, ext: "md", source: nil, bytes: 10), projects: [])
  check("NFC: a decomposed file name is read composed (its kind found from it), the title from it too",
    Array(nfd.utf8) != Array("회의록 FAKE".utf8) && bytes(nd.title, "회의록 FAKE") && bytes(nd.sourceName, "회의록 FAKE.md") && nd.kind == "meeting")
  nd.title = nfd
  nd.sourceName = nfd + ".md"
  let nreq = nd.request()
  var nl = ImportDraft.link("https://www.notion.so/x", projects: [])
  nl.title = nfd
  check("NFC before doc-import and doc-import-link: title, file name and text go composed; the title's length counts that form",
    bytes(nreq["title"], "회의록 FAKE") && bytes(nreq["sourceName"], "회의록 FAKE.md") && bytes(nreq["text"], "본문 회의록 FAKE")
      && bytes(nl.request()["title"], "회의록 FAKE")
      && { var x = nd; x.title = String(repeating: "각", count: 150).decomposedStringWithCanonicalMapping; return x.problem(labels: []) }() == nil)
}
#endif
