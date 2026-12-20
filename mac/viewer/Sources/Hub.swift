// 지식 폴더 (private/knowledge-hub/PLAN.md §3.4), the app's side. The app is built apart from the bot's Swift package, so
// the folder's rules are mirrored here from SlackMeKit (Contracts/Hub.swift: HubLayout.root/check/badScalar/resolved,
// HubProjects, HubDefaults) and pinned by the Kit's own vectors (--selftest). PLAN §10: the folder is
// the owner's, for Claude Code; Slack answers read only the bot's vetted copy knowledge/hub/, which the AGENTS.md line
// names (relative, the same on every install). The save tool stays the judge: what
// the mirror says is shown early, what the save tool answers (error, warnings) is shown after. Also here: what the bot's
// last folder pass left in state/hub.json (counts, never file text), and the work-project picker's reader of
// ~/.claude/projects, which resolves each folder to the folder its sessions ran in by the top-level "cwd" key of the first
// lines of its newest transcript and reads or keeps nothing else.

import Foundation

enum Hub {
  /// HubDefaults.dir.
  static let defaultDir = "~/SlackMe/knowledge"
  /// HubLayout.index.
  static let index = "INDEX.md"
  /// HubLayout.teamLabel.
  static let teamLabel = "_team"

  /// path.resolve for one path against "/": "." and empty parts dropped, ".." steps up, no trailing slash.
  static func normalize(_ p: String) -> String {
    var out: [Substring] = []
    for part in p.split(separator: "/", omittingEmptySubsequences: true) {
      if part == "." { continue }
      if part == ".." {
        if !out.isEmpty { out.removeLast() }
        continue
      }
      out.append(part)
    }
    return "/" + out.joined(separator: "/")
  }

  /// expandHome (config.ts): "~/x" → <home>/x, anything else unchanged.
  static func expandHome(_ p: String, home: String) -> String { p.hasPrefix("~/") ? home + "/" + p.dropFirst(2) : p }

  /// "~/…" for a path under home, else the path (how the app writes folders into the config).
  static func tilde(_ p: String, home: String) -> String {
    let n = normalize(p), h = normalize(home)
    return n.hasPrefix(h + "/") ? "~/" + n.dropFirst(h.count + 1) : n
  }

  /// HubLayout.root: hub.dir trimmed, "~/" expanded, resolved; nil when empty or relative.
  static func root(dir: String, home: String) -> String? {
    let d = dir.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !d.isEmpty else { return nil }
    let e = expandHome(d, home: home)
    guard e.hasPrefix("/") else { return nil }
    return normalize(e)
  }

  /// path.relative(from, to) for two absolute paths.
  static func relative(from: String, to: String) -> String {
    let a = normalize(from).split(separator: "/"), b = normalize(to).split(separator: "/")
    var i = 0
    while i < a.count && i < b.count && a[i] == b[i] { i += 1 }
    return (Array(repeating: "..", count: a.count - i) + b[i...].map(String.init)).joined(separator: "/")
  }

  /// `a` is `b` or inside it.
  static func under(_ a: String, _ b: String) -> Bool { a == b || a.hasPrefix(b == "/" ? "/" : b + "/") }

  enum Check: Equatable {
    case ok
    /// Usable, with a caution the owner must see (a cloud-synced folder).
    case warn(String)
    case refuse(String)
    var usable: Bool { if case .refuse = self { return false } else { return true } }
    var message: String? {
      switch self {
      case .ok: return nil
      case .warn(let m), .refuse(let m): return m
      }
    }
  }

  /// HubLayout.check, word for word (same order, same messages): refused when the typed path is not its real path (a
  /// link, another letter case); the rest compared on real paths, NFC and case folded.
  static func check(dir: String, home: String, dataRoot: String, projectRoots: [String], realPath: (String) -> String = Hub.resolved) -> Check {
    guard let root = root(dir: dir, home: home) else { return .refuse("폴더 위치는 ~/ 또는 / 로 시작하는 경로여야 해요") }
    if root.unicodeScalars.contains(where: badScalar) { return .refuse("폴더 경로에 공백이나 특수 문자가 있으면 안 돼요") }
    let realRoot = realPath(root)
    if realRoot != root { return .refuse("경로에 링크가 있거나 실제 폴더 이름과 달라요 · 실제 위치를 골라 주세요") }
    func key(_ p: String) -> String { p.precomposedStringWithCanonicalMapping.lowercased() }
    let r = key(realRoot), h = key(realPath(normalize(home))), d = key(realPath(normalize(dataRoot)))
    if r == "/" || under(h, r) { return .refuse("홈 폴더나 그 위 폴더는 쓸 수 없어요") }
    for sys in ["/system", "/library", "/usr", "/bin", "/sbin", "/etc", "/private", "/var", "/tmp", "/applications", "/opt", "/cores", "/dev", "/volumes", "/network"]
    where under(r, sys) {
      return .refuse("시스템 폴더나 외장 디스크는 쓸 수 없어요")
    }
    let standard = ["desktop", "documents", "downloads", "library", "movies", "music", "pictures", "public", "applications", "dropbox"]
    if standard.contains(where: { r == h + "/" + $0 }) || (r as NSString).deletingLastPathComponent == h + "/library/cloudstorage" {
      return .refuse("홈의 기본 폴더 자체는 쓸 수 없어요 · 그 안에 새 폴더를 만들어 골라 주세요")
    }
    if under(r, h + "/.claude") { return .refuse("~/.claude 안은 쓸 수 없어요") }
    if under(r, d) || under(d, r) { return .refuse("봇 데이터 폴더 안이나 그 위는 쓸 수 없어요") }
    for p in projectRoots {
      let pr = key(realPath(normalize(expandHome(p, home: home))))
      if under(r, pr) || under(pr, r) { return .refuse("작업 프로젝트 폴더 안이나 그 위는 쓸 수 없어요") }
    }
    for c in [h + "/dropbox", h + "/library/cloudstorage", h + "/library/mobile documents"] where under(r, c) {
      return .warn("클라우드에 동기화되는 폴더예요 · 회사 자료가 클라우드에도 올라가요")
    }
    return .ok
  }

  /// HubLayout.badScalar: whitespace and line/paragraph separators (U+00A0, U+3000 too), control and format characters
  /// (NUL, U+FEFF too), private-use or unassigned scalars, and the glob/quoting characters.
  static func badScalar(_ s: Unicode.Scalar) -> Bool {
    if "*?[]{}()\\\"',".unicodeScalars.contains(s) { return true }
    switch s.properties.generalCategory {
    case .control, .format, .spaceSeparator, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned: return true
    default: return s.properties.isWhitespace
    }
  }

  /// HubLayout.resolved: realpath(3) of the longest existing ancestor, the missing tail appended as given.
  static func resolved(_ p: String) -> String {
    let start = normalize(p)
    var head = start
    var tail: [String] = []
    while true {
      if let c = realpath(head, nil) {
        defer { free(c) }
        return tail.reversed().reduce(String(cString: c)) { $0 == "/" ? "/" + $1 : $0 + "/" + $1 }
      }
      if head == "/" { return start }
      tail.append((head as NSString).lastPathComponent)
      head = (head as NSString).deletingLastPathComponent
    }
  }

  /// The rules as the owner reads them (tutorial and settings).
  static let rules = [
    "~/ 또는 / 로 시작하고, 공백이나 특수 문자( * ? [ ] { } ( ) , \\ 따옴표)가 없는 경로",
    "봇 데이터 폴더와 작업 프로젝트 폴더 밖 (레포에 섞이지 않게)",
    "문서·데스크탑·다운로드 같은 홈의 기본 폴더 자체는 안 돼요 · 그 안에 새 폴더를 만들어요",
    "링크가 아닌 실제 위치, 실제 폴더 이름 그대로 (대소문자까지) · 시스템 폴더와 외장 디스크는 안 돼요",
    "iCloud·Dropbox 같은 클라우드 폴더는 쓸 수 있지만 회사 자료가 클라우드에도 올라가요",
  ]

  /// The AGENTS.md line offered when the folder is on (this copy is the only one): it names the bot-owned copy Slack
  /// answers read (HubLayout.answerRoot, relative to the workspace), never the owner's folder (PLAN §10).
  static let agentsLine =
    "- `knowledge/hub/INDEX.md` — 프로젝트별 지식 (봇이 정리한 것): 결정·설계 문서·회의록 요약·이어가기 메모. 프로젝트마다 `knowledge/hub/<프로젝트>/INDEX.md`"

  /// The words that mark a hub line: this one's, and the older line's that named the owner's folder by its absolute path.
  static let lineMarks = ["— 프로젝트별 지식 (봇이 정리한 것):", "— 프로젝트별 지식 폴더:"]

  /// AGENTS.md with the hub line: a hub line already there (an older location's or wording's) replaced in place, else
  /// added where AgentsPointer.inserted puts a line; nil when the line, or the owner's own line for
  /// knowledge/hub/INDEX.md, is already in.
  static func pointerAdded(to text: String) -> String? {
    let line = agentsLine
    var lines = text.components(separatedBy: "\n")
    if lines.contains(line) { return nil }
    if let i = lines.firstIndex(where: { l in l.hasPrefix("- `") && lineMarks.contains { l.contains($0) } }) {
      lines[i] = line
      return lines.joined(separator: "\n")
    }
    if text.contains("`knowledge/hub/INDEX.md`") { return nil }
    return AgentsPointer.inserted(line, into: text)
  }
}

/// The work projects the folder has a subfolder for (HubProjects.list): the work folders (the projects' and the older
/// knowledge.chatDecisions.projects: WorkProject.roots) that exist, labelled as SessionProjects.workProject labels them (the root relative
/// to home, "/" → "-"; its name when that is empty), the first of a label kept. doc-import takes exactly these labels
/// (and "_team").
enum WorkProjects {
  struct Project: Equatable {
    let label: String
    let root: String
  }

  static func label(root: String, home: String) -> String {
    let r = Hub.normalize(root)
    let rel = Hub.relative(from: home, to: r).replacingOccurrences(of: "/", with: "-")
    return rel.isEmpty ? (r as NSString).lastPathComponent : rel
  }

  static func list(roots: [String], home: String, exists: (String) -> Bool) -> [Project] {
    var out: [Project] = []
    for r in roots {
      let root = Hub.normalize(Hub.expandHome(r, home: home))
      guard exists(root) else { continue }
      let l = label(root: root, home: home)
      if !out.contains(where: { $0.label == l }) { out.append(Project(label: l, root: root)) }
    }
    return out
  }

  /// This install's, from the config as the app last read it.
  static func current() -> [Project] {
    let roots = WorkProject.roots(AppConfig.value(["projects"]), old: AppConfig.value(ProjectRules.oldRoots))
    return list(roots: roots, home: AppPaths.home) { p in
      var dir: ObjCBool = false
      return FileManager.default.fileExists(atPath: p, isDirectory: &dir) && dir.boolValue
    }
  }
}

// MARK: - state/hub.json (the folder pass, agent H): times, counts and warnings only, read leniently

struct HubState: Equatable {
  struct Count: Equatable {
    let key: String
    let n: Int
  }
  struct Project: Equatable {
    let label: String
    var counts: [Count]
  }
  var lastRunAt: Double?
  var root: String?
  /// Work projects by label, then the team folder (label "_team") when it holds anything; counts above zero only.
  var projects: [Project] = []
  var skipped: [Count] = []
  /// The location's caution, the pass's own warnings, then files the folder holds that need a look (paths only).
  var warnings: [String] = []
  /// Folders an earlier hub.dir pointed to, left as they were.
  var previousDirs: [String] = []

  /// Counted things by name: the folder's parts, then what a skip or a flagged file is counted under.
  static let names: [String: String] = [
    "decisions": "결정", "sessions": "작업 기록", "docs": "자료", "memory": "메모", "dualBrain": "dual-brain", "plans": "계획",
    "notes": "노트", "files": "파일", "manual": "직접 넣은 자료", "byHand": "직접 넣은 자료", "recaps": "압축 요약", "slackDecisions": "Slack 결정",
    "private-term": "비공개어", "known-secret": "비밀값", "pem-private-key": "비밀 키", "token-pattern": "토큰 모양", "secret-pattern": "비밀값 모양",
    "too-large": "크기 초과", "not-text": "글 파일 아님", "not-file": "파일 아님", "unreadable": "읽지 못함", "not-project": "프로젝트 메모 아님",
    "not-listed": "목록에서 빠진 프로젝트",
  ]
  static func name(_ k: String) -> String { names[k] ?? k }
  static func projectName(_ label: String) -> String { label == Hub.teamLabel ? "팀 공통" : label }

  /// state/hub.json as the folder pass (agent H) writes it: {"v":1, "lastRunAt", "dir", "location": {"verdict",
  /// "message"}, "projects": {label: {decisions, sessions, docs, memory, dualBrain, plans, notes, manual, lastActivity}},
  /// "team": {slackDecisions, docs, manual}, "skipped": {category: n}, "flagged": [{path, why}], "warnings": [text],
  /// "previousDirs": [dir], "manifests": … (never read here)}. PLAN §10's shape drops "flagged" (hand-placed files are
  /// listed by name only) and adds the answer copy's manifest: keys not read here are ignored, so both shapes read.
  /// Other spellings read too. nil: not a JSON object.
  static func parse(_ data: Data) -> HubState? {
    guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
    func ms(_ v: Any?) -> Double? {
      if isJSONBool(v) { return nil }
      return (v as? Double) ?? (v as? String).flatMap { Event.parseDate($0) }.map { $0.timeIntervalSince1970 * 1000 }
    }
    func int(_ v: Any?) -> Int? { isJSONBool(v) ? nil : (v as? NSNumber)?.intValue }
    func counts(_ v: Any?, skip: Set<String> = []) -> [Count] {
      guard let d = v as? [String: Any] else { return [] }
      return d.keys.sorted().compactMap { k in skip.contains(k) ? nil : int(d[k]).map { Count(key: k, n: $0) } }
    }
    var s = HubState(lastRunAt: ms(obj["lastRunAt"] ?? obj["lastRun"] ?? obj["at"] ?? obj["updatedAt"]))
    s.root = (obj["root"] as? String) ?? (obj["dir"] as? String)
    let notCounts: Set<String> = ["label", "name", "project", "root", "dir", "lastAt", "lastRunAt", "lastActivity", "lastActivityAt", "updatedAt", "at"]
    func project(_ label: String, _ v: Any?) -> Project {
      let o = v as? [String: Any] ?? [:]
      return Project(label: label, counts: (o["counts"] is [String: Any] ? counts(o["counts"]) : counts(o, skip: notCounts)).filter { $0.n > 0 })
    }
    if let d = obj["projects"] as? [String: Any] {
      s.projects = d.keys.sorted().map { project($0, d[$0]) }
    } else if let a = obj["projects"] as? [Any] {
      s.projects = a.compactMap { v in
        guard let o = v as? [String: Any], let l = (o["label"] ?? o["name"] ?? o["project"]) as? String else { return nil }
        return project(l, o)
      }
    }
    if let t = obj["team"] as? [String: Any] {
      let team = project(Hub.teamLabel, t)
      if !team.counts.isEmpty { s.projects.append(team) }
    }
    if let n = int(obj["skipped"]) {
      s.skipped = n > 0 ? [Count(key: "files", n: n)] : []
    } else if let a = obj["skipped"] as? [Any] {
      s.skipped = a.compactMap { v in
        guard let o = v as? [String: Any], let k = (o["category"] ?? o["kind"] ?? o["reason"]) as? String else { return nil }
        return Count(key: k, n: int(o["count"] ?? o["n"]) ?? 1)
      }
    } else {
      s.skipped = counts(obj["skipped"])
    }
    s.skipped = s.skipped.filter { $0.n > 0 }
    var w: [Any] = []
    if let l = obj["location"] as? [String: Any], l["verdict"] as? String != "ok", let m = l["message"] as? String { w.append(m) }
    w += (obj["warnings"] as? [Any]) ?? []
    if let one = obj["warning"] { w.append(one) }
    for k in ["refused", "problem", "error"] { if let t = obj[k] as? String { w.append(t) } }
    for f in (obj["flagged"] as? [Any]) ?? [] {
      guard let o = f as? [String: Any], let path = o["path"] as? String, !path.isEmpty else { continue }
      w.append("확인이 필요한 파일 · \(shortPath(path))" + ((o["why"] as? String).map { " (\(name($0)))" } ?? ""))
    }
    for v in w {
      var text: String?
      if let t = v as? String {
        text = t
      } else if let o = v as? [String: Any] {
        let main = (o["message"] ?? o["text"] ?? o["reason"] ?? o["kind"] ?? o["code"]) as? String
        let path = (o["path"] as? String).map(shortPath)
        let n = int(o["count"]).flatMap { $0 > 1 ? "\($0)건" : nil }
        text = [main, n, path].compactMap { $0 }.joined(separator: " · ")
      }
      if let t = text, !t.isEmpty, !s.warnings.contains(t) { s.warnings.append(t) }
    }
    s.previousDirs = ((obj["previousDirs"] as? [Any]) ?? []).compactMap { $0 as? String }
    return s
  }

  static func text(_ cs: [Count]) -> String { cs.map { "\(name($0.key)) \($0.n)" }.joined(separator: " · ") }
}

// MARK: - ~/.claude/projects: which folder each project's sessions ran in

/// One folder of ~/.claude/projects, resolved. Only the folder's name, the path its sessions ran in (the "cwd" key) and
/// times are known here; no transcript content is ever read into it.
struct ClaudeProjectFolder: Equatable, Identifiable {
  var id: String { folder }
  /// Its name under ~/.claude/projects.
  let folder: String
  /// Where its sessions ran, as the newest transcript's first lines say.
  let cwd: String
  /// The newest transcript's modification time.
  let lastActivity: Date
  /// That folder is on this Mac now.
  let exists: Bool
}

enum ClaudeProjects {
  static let maxLines = 80
  static let maxBytes = 256 << 10

  /// Claude Code names a project's folder after the session's cwd with every UTF-16 unit but A–Z a–z 0–9 made "-"
  /// (SessionMemory.mayHold's rule).
  static func encode(_ path: String) -> String {
    String(decoding: path.utf16.map { u -> UInt16 in (0x30...0x39).contains(u) || (0x41...0x5A).contains(u) || (0x61...0x7A).contains(u) ? u : 0x2D }, as: UTF16.self)
  }

  /// The top-level "cwd" of the first line that has one, among at most `maxLines` lines in the first `maxBytes` bytes
  /// (a line cut by that cap is never read). Each line is decoded into a type that holds "cwd" alone.
  static func readCwd(_ path: String, maxLines: Int = maxLines, maxBytes: Int = maxBytes) -> String? {
    struct Line: Decodable { let cwd: String? }
    guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
    defer { try? fh.close() }
    let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.intValue ?? Int.max
    guard let data = try? fh.read(upToCount: maxBytes), !data.isEmpty else { return nil }
    let whole = size <= data.count  // the last line is complete only when the file ended within the cap
    let decoder = JSONDecoder()
    var start = data.startIndex, lines = 0
    while start < data.endIndex && lines < maxLines {
      let nl = data[start...].firstIndex(of: 0x0A)
      guard nl != nil || whole else { break }
      let end = nl ?? data.endIndex
      lines += 1
      if end > start, let c = (try? decoder.decode(Line.self, from: data[start..<end]))?.cwd, !c.isEmpty { return c }
      guard let nl else { break }
      start = data.index(after: nl)
    }
    return nil
  }

  /// Every folder of `dir` whose newest transcript (a top-level .jsonl that really lies under `dir`) names a cwd that the
  /// folder's own name encodes, newest first. Left out: the bot's own runs (under its data root) and the home folder or
  /// anything above it. `unresolved`: folders whose cwd could not be read or did not match their name. Blocks: call it
  /// off the main thread.
  static func scan(dir: String, dataRoot: String, home: String) -> (folders: [ClaudeProjectFolder], unresolved: Int) {
    let fm = FileManager.default
    let base = canonicalPath(dir)
    guard let names = try? fm.contentsOfDirectory(atPath: dir) else { return ([], 0) }
    var out: [ClaudeProjectFolder] = []
    var unresolved = 0
    let data = Hub.normalize(dataRoot), h = Hub.normalize(home)
    for name in names where !name.hasPrefix(".") {
      let folder = dir + "/" + name
      var isDir: ObjCBool = false
      guard fm.fileExists(atPath: folder, isDirectory: &isDir), isDir.boolValue, Hub.under(canonicalPath(folder), base), canonicalPath(folder) != base
      else { continue }
      let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
      let files = (try? fm.contentsOfDirectory(at: URL(fileURLWithPath: folder), includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []
      let transcripts: [(URL, Date)] = files.compactMap { u in
        guard u.pathExtension == "jsonl", Hub.under(canonicalPath(u.path), base) else { return nil }
        let v = try? u.resourceValues(forKeys: Set(keys))
        guard v?.isRegularFile == true else { return nil }
        return (u, v?.contentModificationDate ?? .distantPast)
      }
      guard let newest = transcripts.max(by: { $0.1 < $1.1 }) else { continue }
      guard let raw = readCwd(newest.0.path), raw.hasPrefix("/"), encode(raw) == name else {
        unresolved += 1
        continue
      }
      let cwd = Hub.normalize(raw)
      if Hub.under(cwd, data) || Hub.under(h, cwd) { continue }
      var cwdDir: ObjCBool = false
      let exists = fm.fileExists(atPath: cwd, isDirectory: &cwdDir) && cwdDir.boolValue
      out.append(ClaudeProjectFolder(folder: name, cwd: cwd, lastActivity: newest.1, exists: exists))
    }
    return (out.sorted { $0.lastActivity > $1.lastActivity }, unresolved)
  }
}

#if SLACKME_SELFTEST
// MARK: - Selftest

/// The mirrors on the same cases as SlackMeKit's vectors (made-up names), state/hub.json, the AGENTS.md line, and the
/// projects reader on FAKE transcripts in a temp folder (nothing under the real ~/.claude is read).
func hubSelftest(_ check: (String, Bool) -> Void) {
  func verdict(_ dir: String, real: ((String) -> String)? = nil) -> Hub.Check {
    Hub.check(dir: dir, home: "/Users/x", dataRoot: "/Users/x/botdata", projectRoots: ["~/proj-a", "/Users/x/work/op"], realPath: real ?? { $0 })
  }
  check("hub location (Kit's cases): a plain folder under home is fine", verdict("~/SlackMe/knowledge") == .ok && verdict("/Users/x/notes/kb") == .ok)
  check("hub location (Kit's cases): Dropbox is usable with a warning", verdict("~/Dropbox/kb").usable && verdict("~/Dropbox/kb") != .ok)
  let refused = [
    "kb", "", "~/My KB", "~/kb*", "~/kb(1)", "/", "~", "/Users", "/Users/x/", "/System/kb", "/private/tmp/kb", "/tmp/kb", "/Volumes/USB/kb",
    "~/.claude/kb", "~/botdata/workspace/kb", "~/botdata/state", "~/proj-a/kb", "/Users/x/work", "/Users/x/work/op/docs",
  ]
  check("hub location (Kit's cases): relative, spaces/globs, /, home and above, system, volumes, ~/.claude, data root, projects refused",
    refused.allSatisfy { !verdict($0).usable })
  check("hub location (Kit's cases): a symlinked path is refused", !verdict("~/kb", real: { $0 == "/Users/x/kb" ? "/Volumes/other/kb" : $0 }).usable)
  let review = [
    "~/Documents", "~/Desktop", "~/Downloads", "~/Library", "~/Pictures", "~/Dropbox", "~/Library/CloudStorage/GoogleDrive-a", "~/kb\u{3000}x", "~/kb\u{00A0}x",
    "~/kb\rx", "~/kb\u{FEFF}x", "~/kb\u{2028}x", "~/BotData/kb", "~/PROJ-A/kb", "/USERS/x",
  ]
  check("hub location (Kit's PLAN §10 cases): standard home folders themselves, a cloud provider's root, odd spaces, case tricks refused",
    review.allSatisfy { !verdict($0).usable })
  check("hub location (Kit's PLAN §10 cases): inside a standard folder or a provider usable; a case-corrected real path refused",
    verdict("~/Documents/kb") == .ok && verdict("~/Dropbox/kb").usable && verdict("~/Library/CloudStorage/GoogleDrive-a/kb").usable
      && !verdict("~/kb", real: { $0 == "/Users/x/kb" ? "/Users/x/KB" : $0 }).usable)
  check("hub location: NUL, private-use and unassigned scalars are bad too; Hangul is fine",
    !verdict("~/kb\u{0}x").usable && !verdict("~/kb\u{E000}").usable && !verdict("~/kb\u{0378}").usable && verdict("~/지식/kb") == .ok)
  check("hub location: the Kit's messages", verdict("~/My KB").message == "폴더 경로에 공백이나 특수 문자가 있으면 안 돼요"
    && verdict("~/proj-a/kb").message == "작업 프로젝트 폴더 안이나 그 위는 쓸 수 없어요" && verdict("~/botdata/state").message == "봇 데이터 폴더 안이나 그 위는 쓸 수 없어요"
    && verdict("~/Dropbox/kb").message?.contains("클라우드") == true && verdict("~/Documents").message == "홈의 기본 폴더 자체는 쓸 수 없어요 · 그 안에 새 폴더를 만들어 골라 주세요"
    && verdict("~/kb", real: { $0 == "/Users/x/kb" ? "/Users/x/KB" : $0 }).message == "경로에 링크가 있거나 실제 폴더 이름과 달라요 · 실제 위치를 골라 주세요")
  let rtmp = NSTemporaryDirectory() + "slackme-selftest-hubres-\(getpid())"
  try? FileManager.default.createDirectory(atPath: rtmp + "/target", withIntermediateDirectories: true)
  try? FileManager.default.createSymbolicLink(atPath: rtmp + "/link", withDestinationPath: rtmp + "/target")
  let real = Hub.resolved(rtmp)
  check("hub resolver (Kit's case): the longest existing part through realpath (links, /var → /private/var), the missing tail kept",
    real.hasPrefix("/private/") && Hub.resolved(rtmp + "/nope/x") == real + "/nope/x" && Hub.resolved(rtmp + "/link/new/kb") == real + "/target/new/kb"
      && !Hub.check(dir: rtmp + "/link/new/kb", home: "/Users/x", dataRoot: "/Users/x/botdata", projectRoots: []).usable)
  try? FileManager.default.removeItem(atPath: rtmp)
  check("hub root: ~/ expanded and resolved, relative is none",
    Hub.root(dir: " ~/K/./a/../ ", home: "/Users/x") == "/Users/x/K" && Hub.root(dir: "K", home: "/Users/x") == nil && Hub.tilde("/Users/x/K/", home: "/Users/x") == "~/K")
  let ps = WorkProjects.list(roots: ["~/a", "~/gone", "~/w/b", "~/a/"], home: "/Users/x") { $0 != "/Users/x/gone" }
  check("work projects (Kit vectors): existing roots, labelled like workProject, a label once",
    ps.map(\.label) == ["a", "w-b"] && ps.map(\.root) == ["/Users/x/a", "/Users/x/w/b"])
  check("work projects: a root outside home and home itself",
    WorkProjects.label(root: "/opt/x", home: "/Users/x") == "..-..-opt-x" && WorkProjects.label(root: "/Users/x", home: "/Users/x") == "x")

  let line = Hub.agentsLine
  check("AGENTS.md hub line: relative (the bot's copy), never the owner's folder",
    line == "- `knowledge/hub/INDEX.md` — 프로젝트별 지식 (봇이 정리한 것): 결정·설계 문서·회의록 요약·이어가기 메모. 프로젝트마다 `knowledge/hub/<프로젝트>/INDEX.md`")
  let tpl = "# 안내\n\n- `knowledge/decisions.md` — 팀 결정.\n- `knowledge/owner-sessions.md` — 작업 기록.\n\n끝.\n"
  let added = Hub.pointerAdded(to: tpl)
  check("AGENTS.md hub line: after the knowledge lines, once",
    added == "# 안내\n\n- `knowledge/decisions.md` — 팀 결정.\n- `knowledge/owner-sessions.md` — 작업 기록.\n\(line)\n\n끝.\n" && Hub.pointerAdded(to: added ?? "") == nil)
  let older = tpl.replacingOccurrences(
    of: "작업 기록.\n", with: "작업 기록.\n- `/Users/x/K/INDEX.md` — 프로젝트별 지식 폴더: 결정·작업 기록·설계 문서·회의록 요약·이어가기 메모 (자동 정리, 프로젝트마다 INDEX.md)\n")
  check("AGENTS.md hub line: the older line naming the owner's folder (absolute) is replaced in place, as is an older wording",
    Hub.pointerAdded(to: older) == added && Hub.pointerAdded(to: older)?.contains("/Users/x/K") == false
      && Hub.pointerAdded(to: "- `knowledge/hub/INDEX.md` — 프로젝트별 지식 (봇이 정리한 것): 옛 문구 FAKE\n") == "\(line)\n")
  check("AGENTS.md hub line: at the end without a knowledge list; the owner's own line for it counts",
    Hub.pointerAdded(to: "규칙") == "규칙\n\n\(line)\n" && Hub.pointerAdded(to: "- `knowledge/hub/INDEX.md` — 내 말로 FAKE\n") == nil)

  // state/hub.json as agent H's pass writes it (made-up values).
  let full = HubState.parse(Data(#"""
    {"v":1,"lastRunAt":1700000000000,"dir":"/Users/x/K","location":{"verdict":"warn","message":"클라우드에 동기화되는 폴더예요"},
     "projects":{"w-b":{"decisions":3,"sessions":12,"docs":0,"memory":0,"dualBrain":0,"plans":0,"notes":0,"manual":0,"lastActivity":"2026-12-15"},
                 "a":{"decisions":0,"sessions":0,"docs":0,"memory":2,"dualBrain":1,"plans":1,"notes":0,"manual":0}},
     "team":{"slackDecisions":9,"docs":1,"manual":0},"skipped":{"private-term":2,"too-large":0},
     "flagged":[{"path":"a/x.md","why":"known-secret"}],"warnings":["클라우드에 동기화되는 폴더예요","직접 고친 파일은 그대로 두고 더 이상 갱신하지 않아요: a/INDEX.md"],
     "previousDirs":["/Users/x/old"],"manifests":{"/Users/x/K":{"a/INDEX.md":{"sha":"FAKE","source":"index"}}}}
    """#.utf8))
  check("hub.json (H's shape): last run, counts above zero per project, the team folder last, skips",
    full?.lastRunAt == 1_700_000_000_000 && full?.root == "/Users/x/K" && full?.projects.map(\.label) == ["a", "w-b", "_team"]
      && full.map { HubState.text($0.projects[1].counts) } == "결정 3 · 작업 기록 12" && full.map { HubState.text($0.projects[0].counts) } == "dual-brain 1 · 메모 2 · 계획 1"
      && full.map { HubState.text($0.projects[2].counts) } == "자료 1 · Slack 결정 9" && full.map { HubState.text($0.skipped) } == "비공개어 2")
  check("hub.json (H's shape): the location's caution once, the pass's warnings, flagged files by path and reason, earlier folders",
    full?.warnings == ["클라우드에 동기화되는 폴더예요", "직접 고친 파일은 그대로 두고 더 이상 갱신하지 않아요: a/INDEX.md", "확인이 필요한 파일 · a/x.md (비밀값)"]
      && full?.previousDirs == ["/Users/x/old"] && HubState.projectName("_team") == "팀 공통")
  let listed = HubState.parse(Data(#"{"lastRunAt":"2023-11-14T22:13:20.000Z","projects":[{"label":"a","decisions":1}],"skipped":3,"warning":{"kind":"location","message":"폴더를 쓸 수 없어요"}}"#.utf8))
  check("hub.json: other spellings (a project list, a skip total, one warning, an ISO time)",
    listed?.lastRunAt == 1_700_000_000_000 && listed?.projects.first?.counts == [.init(key: "decisions", n: 1)] && listed?.skipped == [.init(key: "files", n: 3)]
      && listed?.warnings == ["폴더를 쓸 수 없어요"])
  check("hub.json: not an object is no state", HubState.parse(Data("[]".utf8)) == nil && HubState.parse(Data("x".utf8)) == nil)
  // PLAN §10's shape: no flagged list (hand-placed files only counted), the answer copy's manifest beside the folder's.
  let next = HubState.parse(Data(#"""
    {"v":1,"lastRunAt":1700000000000,"dir":"/Users/x/K","location":{"verdict":"ok"},
     "projects":{"w-b":{"decisions":3,"sessions":12,"manual":2,"lastActivity":"2026-12-15"}},"team":{"slackDecisions":9,"docs":0,"manual":0},
     "skipped":{"private-term":1},"warnings":[],"previousDirs":["/Users/x/old"],
     "manifests":{"/Users/x/K":{"w-b/INDEX.md":{"sha":"FAKE","source":"index"}}},
     "answerCopy":{"dir":"/Users/x/botdata/workspace/knowledge/hub","files":{"w-b/INDEX.md":{"sha":"FAKE","source":"index"}}}}
    """#.utf8))
  check("hub.json (PLAN §10 shape): no flagged list, an answer-copy manifest ignored, hand-placed files as a count",
    next?.projects.map(\.label) == ["w-b", "_team"] && next.map { HubState.text($0.projects[0].counts) } == "결정 3 · 직접 넣은 자료 2 · 작업 기록 12"
      && next?.warnings == [] && next?.previousDirs == ["/Users/x/old"] && next.map { HubState.text($0.skipped) } == "비공개어 1")

  // FAKE transcripts in a temp folder: only "cwd" is ever taken from them.
  let fm = FileManager.default
  let tmp = NSTemporaryDirectory() + "slackme-selftest-projects-\(getpid())"
  defer { try? fm.removeItem(atPath: tmp) }
  func write(_ folder: String, _ file: String, _ lines: [String], age: Double = 0) {
    let d = tmp + "/" + folder
    try? fm.createDirectory(atPath: d, withIntermediateDirectories: true)
    let p = d + "/" + file
    try? (lines.joined(separator: "\n") + "\n").write(toFile: p, atomically: true, encoding: .utf8)
    try? fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000 - age)], ofItemAtPath: p)
  }
  let secret = #""message":{"content":"FAKE transcript text, never read"}"#
  write("-home-o-work-app", "old.jsonl", [#"{"type":"user","cwd":"/home/o/elsewhere",\#(secret)}"#], age: 600)
  write("-home-o-work-app", "new.jsonl", [#"{"type":"summary","summary":"FAKE"}"#, #"{"type":"user","cwd":"/home/o/work/app",\#(secret)}"#])
  write("-home-o-other", "a.jsonl", [#"{"cwd":"/home/o/not-this",\#(secret)}"#])
  write("-home-o-late", "a.jsonl", Array(repeating: #"{"type":"x"}"#, count: 85) + [#"{"cwd":"/home/o/late"}"#])
  write("-home-o-big", "a.jsonl", [#"{"pad":""# + String(repeating: "x", count: 300_000) + #"","cwd":"/home/o/big"}"#])
  write("-home-o-bot-workspace", "a.jsonl", [#"{"cwd":"/home/o/bot/workspace"}"#])
  write("-home-o", "a.jsonl", [#"{"cwd":"/home/o"}"#])
  write("-home-o-nested", "a.jsonl", [#"{"message":{"cwd":"/home/o/nested"}}"#])
  try? "x".write(toFile: tmp + "/notes.txt", atomically: true, encoding: .utf8)
  check("projects reader: the cwd of a FAKE transcript's first lines", ClaudeProjects.readCwd(tmp + "/-home-o-work-app/new.jsonl") == "/home/o/work/app")
  check("projects reader: no cwd past 80 lines, none in a line cut at 256 KB, none nested",
    ClaudeProjects.readCwd(tmp + "/-home-o-late/a.jsonl") == nil && ClaudeProjects.readCwd(tmp + "/-home-o-big/a.jsonl") == nil
      && ClaudeProjects.readCwd(tmp + "/-home-o-nested/a.jsonl") == nil)
  let scan = ClaudeProjects.scan(dir: tmp, dataRoot: "/home/o/bot", home: "/home/o")
  check("projects scan: the newest transcript decides; a cwd its folder name does not encode is unresolved; the bot's runs and home left out",
    scan.folders.map(\.cwd) == ["/home/o/work/app"] && scan.folders.first?.lastActivity == Date(timeIntervalSince1970: 1_700_000_000)
      && scan.folders.first?.exists == false && scan.unresolved == 4)
  check("projects scan: folder names encode like Claude Code's", ClaudeProjects.encode("/Users/x/my.app_2") == "-Users-x-my-app-2" && ClaudeProjects.encode("/a/폴더") == "-a---")
}
#endif
