// The knowledge folder's shared names (private/knowledge-hub/PLAN.md, "Seams"). Every agent uses these and only these:
//   H — the folder pass: every <root>/<label>/ folder except docs/, the per-project INDEX.md and the root INDEX.md
//   D — imported documents: state/docs/<id>/ (through the save tool) and the summaries in <root>/<label>/docs/
//   K — reads only: the session-start pointer (HubText.sessionStart) for a session in a work project
//   U — the app: reads the folder and state/docs/, writes only through the save tool
// PLAN §10 (after the first review): Slack answers read ONLY the bot-owned copy knowledge/hub/ (H writes it from
// vetted sources); the owner's folder is for Claude Code and never in an answering run's read scope.
import Foundation

/// Where things live inside the knowledge folder.
public enum HubLayout {
  /// The folder for what belongs to no single work project (team-wide documents, Slack decisions).
  public static let teamLabel = "_team"
  /// Generated map files (root and every project folder).
  public static let index = "INDEX.md"
  /// A project's decisions (from Claude Code chat decisions and session records).
  public static let decisions = "decisions.md"
  /// Session records: sessions/YYYY-MM/<file>.md.
  public static let sessionsDir = "sessions"
  /// Imported design docs / meeting notes, summarised: docs/<date>-<slug>.md (D writes, H indexes).
  public static let docsDir = "docs"
  /// Claude Code project memory notes, filtered copies.
  public static let memoryDir = "memory"
  /// .dual-brain/MEMORY.md, a filtered copy.
  public static let dualBrain = "dual-brain.md"
  /// .omc/.omx plans, filtered copies (marked as plans, not decisions).
  public static let plansDir = "plans"
  /// .omc/.omx notepads and project memory, filtered copies.
  public static let notesDir = "notes"

  /// The folder's absolute path: `hub.dir` with "~/" expanded and resolved; nil when it is empty or relative (a
  /// relative folder would depend on the process's cwd).
  public static func root(_ hub: Config.Hub, home: String) -> String? {
    let d = jsTrim(hub.dir)
    guard !d.isEmpty else { return nil }
    let expanded = expandHome(d, home: home)
    guard JSPath.isAbsolute(expanded) else { return nil }
    return JSPath.resolve([expanded], cwd: "/")
  }

  /// One project's folder.
  public static func projectDir(root: String, label: String) -> String { JSPath.join(root, label) }

  /// The verdict on a folder location.
  public enum Check: Sendable, Equatable {
    case ok
    /// Usable, with a caution the owner must see (a cloud-synced folder).
    case warn(String)
    case refuse(String)

    public var usable: Bool {
      if case .refuse = self { return false }
      return true
    }
  }

  /// THE location check (H's pass, D's summaries, the save tool and the app all call this one). The folder is the
  /// owner's — Claude Code sessions and the SessionStart pointer use it; Slack answers never read it (they read the
  /// bot-owned copy `knowledge/hub/`, PLAN §10). Refused: not absolute/~/; whitespace, control or format characters and
  /// * ? [ ] { } ( ) \ " ' , ; `/`, the home folder or anything above it; the standard home folders themselves
  /// (Desktop, Documents, Downloads, Library, Movies, Music, Pictures, Public, Applications, Dropbox, a cloud provider's
  /// root); system folders and external volumes; ~/.claude; inside or above the data root or a work-project root; a
  /// path whose real location differs from what was typed (a symlink, or another letter case — the Mac's volumes
  /// ignore case). Comparisons use real paths (the longest existing part resolved), NFC and case folded. Warned: a
  /// folder inside a cloud-synced folder. `realPath` resolves a path that may not exist yet (injected for tests).
  public static func check(
    _ hub: Config.Hub, home: String, dataRoot: String, projectRoots: [String], realPath: (String) -> String = HubLayout.resolved
  ) -> Check {
    guard let root = root(hub, home: home) else { return .refuse("폴더 위치는 ~/ 또는 / 로 시작하는 경로여야 해요") }
    if root.unicodeScalars.contains(where: badScalar) { return .refuse("폴더 경로에 공백이나 특수 문자가 있으면 안 돼요") }
    let realRoot = realPath(root)
    if realRoot != root { return .refuse("경로에 링크가 있거나 실제 폴더 이름과 달라요 · 실제 위치를 골라 주세요") }
    func key(_ p: String) -> String { p.precomposedStringWithCanonicalMapping.lowercased() }
    let r = key(realRoot)
    let h = key(realPath(JSPath.resolve([home], cwd: "/")))
    let d = key(realPath(JSPath.resolve([dataRoot], cwd: "/")))
    func under(_ a: String, _ b: String) -> Bool { a == b || a.hasPrefix(b == "/" ? "/" : b + "/") }
    if r == "/" || under(h, r) { return .refuse("홈 폴더나 그 위 폴더는 쓸 수 없어요") }
    for sys in ["/system", "/library", "/usr", "/bin", "/sbin", "/etc", "/private", "/var", "/tmp", "/applications", "/opt", "/cores", "/dev",
                "/volumes", "/network"] where under(r, sys) {
      return .refuse("시스템 폴더나 외장 디스크는 쓸 수 없어요")
    }
    let standard = ["desktop", "documents", "downloads", "library", "movies", "music", "pictures", "public", "applications", "dropbox"]
    if standard.contains(where: { r == JSPath.join(h, $0) }) || JSPath.dirname(r) == JSPath.join(h, "library", "cloudstorage") {
      return .refuse("홈의 기본 폴더 자체는 쓸 수 없어요 · 그 안에 새 폴더를 만들어 골라 주세요")
    }
    if under(r, JSPath.join(h, ".claude")) { return .refuse("~/.claude 안은 쓸 수 없어요") }
    if under(r, d) || under(d, r) { return .refuse("봇 데이터 폴더 안이나 그 위는 쓸 수 없어요") }
    for p in projectRoots {
      let pr = key(realPath(JSPath.resolve([expandHome(p, home: home)], cwd: "/")))
      if under(r, pr) || under(pr, r) { return .refuse("작업 프로젝트 폴더 안이나 그 위는 쓸 수 없어요") }
    }
    for c in [JSPath.join(h, "dropbox"), JSPath.join(h, "library", "cloudstorage"), JSPath.join(h, "library", "mobile documents")] where under(r, c) {
      return .warn("클라우드에 동기화되는 폴더예요 · 회사 자료가 클라우드에도 올라가요")
    }
    return .ok
  }

  /// What a folder path may not hold: whitespace and line/paragraph separators (incl. U+00A0, U+3000), control and
  /// format characters (incl. NUL, U+FEFF), private-use or unassigned scalars, and the glob/quoting characters.
  static func badScalar(_ s: Unicode.Scalar) -> Bool {
    if "*?[]{}()\\\"',".unicodeScalars.contains(s) { return true }
    switch s.properties.generalCategory {
    case .control, .format, .spaceSeparator, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned: return true
    default: return s.properties.isWhitespace
    }
  }

  /// The real path of `p` even when its end does not exist yet: realpath(3) of the longest existing ancestor, then the
  /// missing tail appended as given (URL.resolvingSymlinksInPath leaves a path untouched when any part is missing).
  public static func resolved(_ p: String) -> String {
    let start = JSPath.resolve([p], cwd: "/")
    var head = start
    var tail: [String] = []
    while true {
      if let c = realpath(head, nil) {
        defer { free(c) }
        return tail.reversed().reduce(String(cString: c)) { JSPath.join($0, $1) }
      }
      if head == "/" { return start }
      tail.append(JSPath.basename(head))
      head = JSPath.dirname(head)
    }
  }

  /// The bot-owned copy Slack answers read (PLAN §10): <workspace>/knowledge/hub/. Only the folder pass writes it.
  public static let answerDirName = "hub"
  public static func answerRoot(knowledgeDir: String) -> String { JSPath.join(knowledgeDir, answerDirName) }
}

/// The work projects the folder has one subfolder for: the configured roots (knowledge.chatDecisions.projects) that
/// exist on this Mac, labelled as SessionProjects.workProject labels a session's cwd. Roots that do not exist are left
/// out (a stale entry must not make an empty folder).
public enum HubProjects {
  public struct Project: Sendable, Equatable {
    public var label: String
    public var root: String
  }

  public static func list(_ cfg: Config, home: String, exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> [Project] {
    var out: [Project] = []
    for r in cfg.knowledge.chatDecisions?.projects ?? [] {
      let root = JSPath.resolve([expandHome(r, home: home)], cwd: "/")
      guard exists(root), let label = SessionProjects.workProject(cwd: root, roots: [r], home: home, currentDirectory: "/") else { continue }
      if !out.contains(where: { $0.label == label }) { out.append(Project(label: label, root: root)) }
    }
    return out
  }
}

/// One imported document: state/docs/<id>/meta.json. The save tool's doc-import creates it (status pending); D's
/// digest pass moves it to done / rejected / failed; doc-delete removes the whole state/docs/<id>/ folder and the summary.
public struct DocMeta: Sendable, Equatable {
  public enum Kind: String, Sendable, CaseIterable {
    case design, meeting, other
    public var label: String {
      switch self {
      case .design: "설계 문서"
      case .meeting: "회의록"
      case .other: "자료"
      }
    }
  }

  public enum Status: String, Sendable, CaseIterable { case pending, done, rejected, failed }

  /// "YYYYMMDD-HHMMSS-<6 hex>" (DocsInbox.newID): sorts by import time, safe as a folder name.
  public var id: String
  public var title: String
  public var kind: Kind
  /// A work-project label (HubProjects) or HubLayout.teamLabel.
  public var project: String
  /// YYYY-MM-DD: the document's own date when given, else the import day.
  public var date: String
  /// ms.
  public var addedAt: Double
  /// The dropped file's name, or "붙여넣기" for pasted text.
  public var sourceName: String
  /// The kept original's extension (state/docs/<id>/source.<ext>); nil for pasted text.
  public var sourceExt: String?
  /// A link import (PLAN §9): the https URL the digest fetches first (text.md does not exist until then); nil otherwise.
  public var sourceURL: String?
  /// Length of the extracted text (UTF-16 units).
  public var chars: Int
  public var status: Status
  /// The summary, relative to the knowledge folder root ("<label>/docs/<file>.md"), once done.
  public var summaryFile: String?
  /// rejected / failed: why, in words for the app (never document content).
  public var reason: String?
  /// ms.
  public var updatedAt: Double?
  var extra: JSObject

  public init(
    id: String, title: String, kind: Kind, project: String, date: String, addedAt: Double, sourceName: String, sourceExt: String?,
    chars: Int, status: Status = .pending
  ) {
    self.id = id
    self.title = title
    self.kind = kind
    self.project = project
    self.date = date
    self.addedAt = addedAt
    self.sourceName = sourceName
    self.sourceExt = sourceExt
    self.chars = chars
    self.status = status
    extra = JSObject()
  }

  static let known: Set<String> = [
    "v", "id", "title", "kind", "project", "date", "addedAt", "sourceName", "sourceExt", "chars", "status", "summaryFile", "reason", "updatedAt",
    "sourceURL",
  ]

  public init(json v: JSONValue) {
    let r = RecordReader(v)
    self.init(
      id: r.string("id"), title: r.string("title"), kind: Kind(rawValue: r.string("kind")) ?? .other, project: r.string("project"),
      date: r.string("date"), addedAt: r.number("addedAt"), sourceName: r.string("sourceName"), sourceExt: r.optString("sourceExt"),
      chars: r.int("chars"), status: Status(rawValue: r.string("status")) ?? .pending)
    summaryFile = r.optString("summaryFile")
    sourceURL = r.optString("sourceURL")
    reason = r.optString("reason")
    updatedAt = r.optNumber("updatedAt")
    extra = r.extra(Self.known)
  }

  public var json: JSONValue {
    var w = RecordWriter()
    w.put("v", 1 as Int)
    w.put("id", id)
    w.put("title", title)
    w.put("kind", kind.rawValue)
    w.put("project", project)
    w.put("date", date)
    w.put("addedAt", addedAt)
    w.put("sourceName", sourceName)
    w.put("sourceExt", sourceExt)
    w.put("sourceURL", sourceURL)
    w.put("chars", chars)
    w.put("status", status.rawValue)
    w.put("summaryFile", summaryFile)
    w.put("reason", reason)
    w.put("updatedAt", updatedAt)
    w.merge(extra)
    return w.json
  }
}

/// state/docs/: the owner-only inbox of imported documents (never read by Slack answers: answer runs cannot read state/).
public enum DocsInbox {
  public static func dir(stateDir: String) -> String { JSPath.join(stateDir, "docs") }
  public static func docDir(stateDir: String, id: String) -> String { JSPath.join(dir(stateDir: stateDir), id) }
  public static let meta = "meta.json"
  /// The extracted text the digest reads.
  public static let text = "text.md"
  public static func source(ext: String) -> String { "source.\(ext)" }
  /// What the save tool accepts.
  public static let maxTextChars = 400_000
  public static let maxSourceBytes = 25 << 20
  public static let sourceExts: Set<String> = ["md", "markdown", "txt", "pdf", "docx", "rtf", "html", "htm"]
  /// A valid id (what doc-delete and the digest accept as a folder name).
  public static func validID(_ id: String) -> Bool {
    id.range(of: #"^[0-9]{8}-[0-9]{6}-[0-9a-f]{6}$"#, options: .regularExpression) != nil
  }
}

/// The texts put in front of a model about the folder.
public enum HubText {
  /// K: the SessionStart additionalContext for a session in work project `label` (only when that project's INDEX.md
  /// exists). Short on purpose: a pointer, not the content.
  public static func sessionStart(root: String, label: String) -> String {
    "팀 지식 폴더 — 이 프로젝트: \(JSPath.join(root, label, HubLayout.index)) (결정·작업 기록·설계 문서·회의록 요약·이어가기 메모). "
      + "설계나 결정, 이전 작업 맥락이 필요하면 먼저 읽어 보세요. 팀 전체와 다른 프로젝트: \(JSPath.join(root, HubLayout.index))"
  }

  /// U: the AGENTS.md line offered when the folder is on. Relative to the answering run's workspace: it names the
  /// bot-owned copy (HubLayout.answerRoot), never the owner's folder (PLAN §10).
  public static let agentsLine =
    "- `knowledge/hub/INDEX.md` — 프로젝트별 지식 (봇이 정리한 것): 결정·설계 문서·회의록 요약·이어가기 메모. 프로젝트마다 `knowledge/hub/<프로젝트>/INDEX.md`"
}
