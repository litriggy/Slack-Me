// SlackMeKnowledge (agent D, except Render/): what the answering model knows about the owner and the team, written
// under workspace/knowledge/ (owner-only parts under state/):
//   OwnerMemory       owner.ts: tone samples (owner-voice.md), distilled positions (owner-learned.md), profile copies
//   DecisionLog       knowledge.ts: the channel decision log (decisions.md, archive/YYYY-MM.md)
//   HistoryExport     history.ts: merged PRs and team commits (gh/git), the owner's project notes
//   ChatDecisions     chat-decisions.ts: the owner's decisions from his Claude Code sessions (owner-chat-decisions.md)
//   SessionMemory     plan §11.C–G, Swift only: one work record per allowlisted Claude Code session (owner-sessions/)
//   BotKnowledge      the @BotActor KnowledgeService the poll loop calls
//   KnowledgeCommands the bodies of `slackme-bot history | digest | chat-decisions-* | owner-backfill | session-memory`
// Not here: Render/ (site and tour HTML behind Kit's ReviewPages) is agent A's; knowledge/reviews.md is agent E's.
// Codex/agy session importers are deferred (plan §11.A). Every root ($HOME, ~/.claude/projects) is a parameter: nothing
// in this module reads the real home on its own.
import Foundation
import SlackMeKit

/// Small helpers the knowledge files share (JS behaviour where TS parity matters).
public enum Knowledge {
  /// `/\s+/g` → " " (the TS `.replace(/\s+/g, " ")` every file format uses).
  static let ws = JSRegex(#"\s+"#, "g")
  static func collapse(_ s: String) -> String { ws.replace(s, with: " ") }

  /// `arr.slice(start, end)` with JS semantics (negative from the end, clamped).
  public static func slice<T>(_ a: [T], _ start: Int, _ end: Int? = nil) -> [T] {
    let n = a.count
    func clamp(_ i: Int) -> Int { i < 0 ? max(0, n + i) : min(i, n) }
    let s = clamp(start)
    let e = end.map(clamp) ?? n
    return s < e ? Array(a[s..<e]) : []
  }

  /// `fs.readdirSync(dir)`: Node (libuv scandir) returns names sorted by bytes (strcmp).
  static func readdir(_ dir: String) throws(FS.Failure) -> [String] {
    try FS.readdir(dir).sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
  }

  /// history.ts writeIfChanged: writes only when the content differs; true when it wrote.
  @discardableResult
  static func writeIfChanged(_ file: String, _ text: String, mode: mode_t = 0o666) throws(FS.Failure) -> Bool {
    if let cur = try? FS.readText(file), jsStrictEquals(cur, text) { return false }
    try FS.mkdirp(JSPath.dirname(file))
    try FS.writeFile(file, text, mode: mode)
    return true
  }

  /// `fs.rmSync(p)` (no `recursive`): a directory throws Node's ERR_FS_EISDIR text, anything else is unlinked.
  static func rmFile(_ p: String) throws {
    if let st = try? FS.stat(p), st.isDirectory {
      throw BotError("Path is a directory: rm returned EISDIR (is a directory) \(p)", name: "SystemError")
    }
    FS.rm(p)
  }

  // MARK: Slack ids (trigger.ts: Kit's SlackIds, shared with Core's Trigger)

  /// trigger.ts isDmChannel: 1:1 DM ids start with D.
  public static func isDmChannel(_ id: String, type: String? = nil) -> Bool { SlackIds.isDmChannel(id, type: type) }

  /// trigger.ts mentions: <@U123> and the labelled <@U123|Name>.
  public static func mentions(_ text: String, _ userId: String) -> Bool { SlackIds.mentions(text, userId) }

  // MARK: transcripts

  /// One complete transcript line and the byte offset right after it (chat-decisions.ts Line).
  public struct Line: Sendable, Equatable {
    public var text: String
    public var end: Int
    public init(text: String, end: Int) {
      self.text = text
      self.end = end
    }
  }

  /// chat-decisions.ts readNewLines: the complete lines appended since `offset` (a line still being written is left for
  /// next time); an offset beyond the size means the file was replaced or truncated: start over. Byte offsets.
  public static func readNewLines(_ file: String, offset: Int) throws -> (lines: [Line], end: Int) {
    let size = try FS.stat(file).size
    let from = offset > size ? 0 : offset
    if size == from { return ([], from) }
    let buf = try readRange(file, from: from, count: size - from)
    var lines: [Line] = []
    var start = 0
    var i = 0
    while i < buf.count {
      if buf[i] == 0x0A {
        let text = String(decoding: buf[start..<i], as: UTF8.self)
        if !jsTrim(text).isEmpty { lines.append(Line(text: text, end: from + i + 1)) }
        start = i + 1
      }
      i += 1
    }
    return (lines, from + start)
  }

  /// Up to `count` bytes of `file` from `from` (fewer when the file is shorter).
  static func readRange(_ file: String, from: Int, count: Int) throws(FS.Failure) -> [UInt8] {
    let fd = open(file, O_RDONLY | O_CLOEXEC)
    if fd < 0 { throw FS.failure(errno, "open", file) }
    defer { close(fd) }
    var buf = [UInt8](repeating: 0, count: count)
    var got = 0
    while got < count {
      let n = buf.withUnsafeMutableBytes { pread(fd, $0.baseAddress! + got, count - got, off_t(from + got)) }
      if n < 0 {
        if errno == EINTR { continue }
        throw FS.failure(errno, "read", file)
      }
      if n == 0 { break }
      got += n
    }
    return got == count ? buf : Array(buf[0..<got])
  }

  /// Is `p` the directory `dir` or under it (both resolved)?
  static func isUnder(_ p: String, _ dir: String) -> Bool {
    let a = JSPath.resolve([p], cwd: "/")
    let d = JSPath.resolve([dir], cwd: "/")
    return a == d || jsStartsWith(a, d == "/" ? "/" : d + "/")
  }
}

/// Everything the knowledge parts share: one value built at start (the TS module-level constants: KNOWLEDGE_DIR,
/// STATE_DIR, the persona prompts, the pack's texts, os.homedir()).
public struct KnowledgeContext: Sendable {
  public var cfg: Config
  public var paths: Paths
  /// The bot's environment (PRIVATE_TERMS, …).
  public var env: BotEnv
  /// Prompts (persona()) and the principal's tokens (name, nameI, nameDa).
  public var persona: PersonaContext
  /// The pack's describe: texts (decisionsTitle, commitsNote), stripEnv (git/gh children), secretFileEnvs.
  public var pack: PackDescription
  public var clock: any Clock
  /// The owner's home: "~" in config paths, project labels (workProject), ~/.claude/projects. Production passes the real
  /// home; tests pass a fixture HOME.
  public var home: String
  /// Local dates (TS uses the process time zone).
  public var timeZone: TimeZone

  public init(
    cfg: Config, paths: Paths, env: BotEnv, persona: PersonaContext, pack: PackDescription = .none, clock: any Clock = SystemClock(),
    home: String, timeZone: TimeZone = .current
  ) {
    self.cfg = cfg
    self.paths = paths
    self.env = env
    self.persona = persona
    self.pack = pack
    self.clock = clock
    self.home = home
    self.timeZone = timeZone
  }

  /// The common construction: persona from the config, env and pack (as TS builds its prompts at import).
  public init(
    cfg: Config, paths: Paths, env: BotEnv, pack: PackDescription = .none, clock: any Clock = SystemClock(), home: String,
    timeZone: TimeZone = .current
  ) {
    self.init(
      cfg: cfg, paths: paths, env: env, persona: PersonaContext(cfg: cfg, env: env, pack: pack), pack: pack, clock: clock, home: home,
      timeZone: timeZone)
  }

  public var knowledgeDir: String { paths.knowledgeDir }
  /// answer.ts privateTerms().
  public func privateTerms() -> [String] { Egress.privateTerms(env: env) }
  /// persona.ts tokens()[key] for the configured principal.
  public func token(_ key: String) -> String { Persona.tokens(persona.principal).first { $0.key == key }?.value ?? "" }
  /// packs.ts packText(key, fallback).
  public func packText(_ key: String, _ fallback: String) -> String { pack.text(key, fallback) }
  /// Where the owner's Claude Code transcripts live: <home>/.claude/projects (home is the injected one).
  public var claudeProjectsDir: String { JSPath.join(home, ".claude", "projects") }
}
