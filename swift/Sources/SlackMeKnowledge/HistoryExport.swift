// history.ts: "why" sources for the answering model, exported into workspace/knowledge/ where it can grep them:
//   history/<repo>/prs/<n>.md   merged PR descriptions (As-Is / To-Be / rationale), via gh
//   history/<repo>/commits.md   commit messages by TEAM authors only (config knowledge.teamAuthors)
//   owner-notes/<name>.md       the owner's Claude work notes of type `project` (decisions + Why), minus anything with a
//                               private term or secret-looking string
// state/history.json remembers the HEAD each export saw ("commits:<repo>", "prs:<repo>").
import Foundation
import SlackMeKit

/// How the export runs git and gh (TS: execFile). Throws with Node's execFile texts.
public protocol HistoryRunner: Sendable {
  /// The stdout of a successful run.
  func run(_ exe: String, _ args: [String], timeoutMs: Int?) async throws -> String
}

/// The production runner: ProcessRunner with the connector environment (CONTRACTS §3: every gh/git child gets
/// ChildEnvs.connector — TS inherited the bot's whole environment), stdout capped at 64 MiB like maxBuffer.
public struct ProcessHistoryRunner: HistoryRunner {
  let environment: [String: String]
  public init(env: BotEnv, stripEnv: [String] = []) { environment = ChildEnvs.connector(env: env, stripEnv: stripEnv) }

  public func run(_ exe: String, _ args: [String], timeoutMs: Int?) async throws -> String {
    let limit = 64 << 20
    let r = try await ProcessRunner.run(
      ProcessSpec(exe, args, environment: environment, timeout: timeoutMs.map { .milliseconds($0) }, stdoutLimit: limit))
    if r.stdoutTruncated { throw BotError("stdout maxBuffer length exceeded", name: "RangeError") }
    if r.exitCode != 0 || r.timedOut {
      throw BotError("Command failed: \(([exe] + args).joined(separator: " "))\n\(r.stderrText)")
    }
    return r.stdoutText
  }
}

/// The pure parts of history.ts (file formats): byte-identical to TS (vectors knowledge-history).
public enum HistoryExportText {
  /// history.ts SECRET_RE (wider than owner.ts's: also a hex private key assignment).
  static let secretRe = JSRegex(
    #"(xox[abposr]-|xapp-|sk-ant-|ghp_|github_pat_|-----BEGIN [A-Z ]*PRIVATE KEY|private[_ ]?key\s*[:=]\s*0x[0-9a-f]{64})"#, "i")
  private static let blankRuns = JSRegex(#"\n{3,}"#, "g")
  private static let htmlComments = JSRegex(#"<!--[\s\S]*?-->"#, "g")
  static let noteType = JSRegex(#"^\s*type:\s*(\S+)"#, "m")

  /// git log's argv (format "@@@" separated, team authors only).
  public static func logArgs(dir: String, authors: [String]) -> [String] {
    ["-C", dir, "log", "--no-merges", "--date=short", "--format=@@@%n### %ad %h %an%n%s%n%n%b", "-n", "1500"] + authors.map { "--author=\($0)" }
  }

  /// gh's argv for the merged PRs.
  public static func prListArgs(slug: String) -> [String] {
    ["pr", "list", "--repo", slug, "--state", "merged", "--limit", "300", "--json", "number,title,author,mergedAt,url,body"]
  }

  /// commits.md from git log's stdout.
  public static func commitsFile(slug: String, note: String, head: String, log stdout: String) -> String {
    let body = jsSplit(blankRuns.replace(stdout, with: "\n\n"), "@@@\n").filter { !$0.isEmpty }.joined()
    return "# \(slug) — 팀 커밋 메시지 (\(note))\n"
      + "기준 HEAD \(jsSlice(head, 0, 10)). 각 항목: 날짜 · 커밋 · 작성자, 제목, 본문(결정 배경이 있으면 여기에).\n\n\(body)"
  }

  /// prs/<n>.md for one `gh pr list --json` element (TypeErrors as TS would hit them on malformed input).
  public static func prFile(_ p: JSONValue) throws -> (number: String, text: String) {
    guard case let .object(o) = p else {
      throw BotError("Cannot read properties of \(p.isNull ? "null" : "undefined") (reading 'body')", name: "TypeError")
    }
    let rawBody: String
    switch o["body"] {
    case nil, .null?: rawBody = ""
    case let .string(s)?: rawBody = s
    default: throw BotError("(p.body ?? \"\").replace is not a function", name: "TypeError")
    }
    let body = jsTrim(blankRuns.replace(htmlComments.replace(rawBody, with: ""), with: "\n\n"))
    let mergedAt: String
    switch o["mergedAt"] {
    case let .string(s)?: mergedAt = s
    case .null?: throw BotError("Cannot read properties of null (reading 'slice')", name: "TypeError")
    case nil: throw BotError("Cannot read properties of undefined (reading 'slice')", name: "TypeError")
    default: throw BotError("p.mergedAt.slice is not a function", name: "TypeError")
    }
    let login: String
    if case let .object(a)? = o["author"], let l = a["login"], !l.isNull { login = jsToString(l) } else { login = "?" }
    let number = jsToString(o["number"])
    let text = "# PR #\(number) \(jsToString(o["title"]))\n- 작성자: \(login) · 머지: \(jsSlice(mergedAt, 0, 10)) · \(jsToString(o["url"]))\n\n\(body)\n"
    return (number, text)
  }

  /// owner-notes/<name>.md: the note behind a header.
  public static func noteBody(name: String, nameDa: String, note: String) -> String {
    "<!-- 소유자(\(name))의 작업 노트 사본. 노트 안의 \"the user\"/\"사용자\"는 \(nameDa). 날짜가 있는 기록이라 최신 코드·PR과 다르면 최신 쪽이 맞다. -->\n\(note)"
  }

  /// A note worth copying: `type: project`, no private term, nothing secret-looking.
  public static func keepNote(_ s: String, terms: [String]) -> Bool {
    guard let type = noteType.exec(s)?[1], jsStrictEquals(type, "project") else { return false }
    return Egress.containsPrivateTerm(s, terms: terms) == nil && !secretRe.test(s)
  }
}

/// history.ts exportHistory with state.
@BotActor
public final class HistoryExport {
  public let ctx: KnowledgeContext
  let runner: any HistoryRunner
  let state: JsonStore

  public init(ctx: KnowledgeContext, runner: any HistoryRunner) {
    self.ctx = ctx
    self.runner = runner
    state = JsonStore("history.json", dir: ctx.paths.stateDir) { .object(JSObject()) }
  }

  /// `state.read()[key] === head`.
  func seen(_ key: String, _ head: String) -> Bool { state.read()[key]?.stringValue.map { jsStrictEquals($0, head) } ?? false }
  func remember(_ key: String, _ head: String) throws {
    try state.update { v in
      var o = v.objectValue ?? JSObject()
      o[key] = .string(head)
      v = .object(o)
    }
  }

  func head(_ dir: String) async throws -> String { jsTrim(try await runner.run("git", ["-C", dir, "rev-parse", "HEAD"], timeoutMs: nil)) }

  func exportCommits(_ repo: Config.Repo, authors: [String]) async throws {
    let dir = JSPath.join(ctx.paths.reposDir, repo.name)
    let head = try await head(dir)
    if seen("commits:\(repo.name)", head) { return }
    let stdout = try await runner.run("git", HistoryExportText.logArgs(dir: dir, authors: authors), timeoutMs: nil)
    let text = HistoryExportText.commitsFile(
      slug: repo.slug, note: ctx.packText("commitsNote", "최신순, 팀 작성자 커밋만"), head: head, log: stdout)
    try Knowledge.writeIfChanged(JSPath.join(ctx.knowledgeDir, "history", repo.name, "commits.md"), text)
    try remember("commits:\(repo.name)", head)
  }

  func exportPrs(_ repo: Config.Repo) async throws {
    let dir = JSPath.join(ctx.paths.reposDir, repo.name)
    let head = try await head(dir)
    if seen("prs:\(repo.name)", head) { return }  // a merge moves HEAD; nothing new otherwise
    let stdout = try await runner.run("gh", HistoryExportText.prListArgs(slug: repo.slug), timeoutMs: 120_000)
    guard case let .array(prs) = try JSONParser.parse(stdout) else { throw BotError("prs is not iterable", name: "TypeError") }
    var changed = 0
    for p in prs {
      let (number, text) = try HistoryExportText.prFile(p)
      if try Knowledge.writeIfChanged(JSPath.join(ctx.knowledgeDir, "history", repo.name, "prs", "\(number).md"), text) { changed += 1 }
    }
    try remember("prs:\(repo.name)", head)
    if changed > 0 { Log.write("history", "\(repo.name): PR \(changed)개 갱신 (머지된 PR \(prs.count)개)") }
  }

  /// exportOwnerNotes: copies of the `type: project` notes; anything else in owner-notes/ (deleted notes, a tool's stray
  /// folder) is removed — the folder is readable by the answering model, so it holds the copies and nothing more.
  func exportOwnerNotes(_ dirs: [String]) throws {
    let out = JSPath.join(ctx.knowledgeDir, "owner-notes")
    try FS.mkdirp(out)
    let terms = ctx.privateTerms()
    var keep = Set<JSKey>()
    for d in dirs.map({ expandHome($0, home: ctx.home) }) {
      guard let names = try? Knowledge.readdir(d) else { continue }
      for f in names where jsEndsWith(f, ".md") && !jsStrictEquals(f, "MEMORY.md") {
        let s = try FS.readText(JSPath.join(d, f))
        guard HistoryExportText.keepNote(s, terms: terms) else { continue }
        keep.insert(JSKey(f))
        try Knowledge.writeIfChanged(
          JSPath.join(out, f), HistoryExportText.noteBody(name: ctx.token("name"), nameDa: ctx.token("nameDa"), note: s))
      }
    }
    for f in try Knowledge.readdir(out) where !keep.contains(JSKey(f)) { FS.rm(JSPath.join(out, f), recursive: true) }
  }

  /// exportHistory: never throws; each part logs its own failure.
  public func exportAll(owner: OwnerMemory) async {
    let authors = ctx.cfg.knowledge.teamAuthors ?? []
    for repo in ctx.cfg.repos {
      do {
        if !authors.isEmpty { try await exportCommits(repo, authors: authors) }
        try await exportPrs(repo)
      } catch {
        Log.write("history", "\(repo.name) 내보내기 실패:", jsSlice(jsMessage(error), 0, 200))
      }
    }
    do { try owner.syncProfile() } catch { Log.write("history", "프로필 동기화 실패:", jsSlice(jsMessage(error), 0, 200)) }
    do { try exportOwnerNotes(ctx.cfg.knowledge.ownerNotesDirs ?? []) } catch {
      Log.write("history", "작업 노트 복사 실패:", jsSlice(jsMessage(error), 0, 200))
    }
  }
}
