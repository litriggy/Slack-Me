// Plan §11 (Swift only): per-session work memory. Every intervalMin, one background pass (never overlapping, also not
// with a `slackme-bot session-memory run` in another process) reads what allowlisted Claude Code sessions appended since
// the last pass, distils it with a tool-less text run (--json-schema = SessionRecord.jsonSchema) into one record per
// session, and writes:
//   <base>/owner-sessions/YYYY-MM/YYYY-MM-DD-<project>-<sid8>.md   one file per session
//   <base>/owner-sessions.md                                       the index, newest first, keepSessions lines
//   state/session-memory/archive/YYYY-MM/…                         files older than keepDays (retention "archive") and
//                                                                  those of projects taken off the allowlist (every pass)
// <base> is workspace/knowledge (audience "answer": the answering model may cite them) or state/session-memory
// (audience "owner": the app only); the archive is owner-only whatever the audience: archived sessions are no answer
// material. Cursor and warnings: state/session-memory.json (SEAMS L1):
//   {"v":1,"lastRunAt":ms,"since":ms,"sessions":{"<id>":{"transcript","project","offset","startedAt","lastAt","file",
//    "record",…}},"warning":{"kind","count","at"},"dropped":{"<egress category>":n}}
// Sources of work: the queue (state/claude-sessions.queue, READ ONLY here — chat-decisions keeps it short), the
// sessions already in the cursor, and an idle scan of <home>/.claude/projects (transcripts idle for idleMin with no
// SessionEnd). Only .jsonl files that really lie under that transcripts root are ever read (a queue line can name any
// path), and the idle scan opens only folders named exactly after an allowlisted root. A chunk the model keeps failing
// on is given up after 3 tries (once a distil elsewhere worked), so one bad chunk never stops the rest. Never touched:
// owner-chat-decisions.md and chat-decisions.json (their engine is the single writer), and Claude Code's own memory.
import Foundation
import SlackMeKit
import SlackMeLLM

/// The cursor file (state/session-memory.json).
public struct SessionMemoryState: Sendable, Equatable {
  public struct Session: Sendable, Equatable {
    public var transcript: String
    public var project: String
    public var cwd: String
    /// Bytes of the transcript already read.
    public var offset: Int
    /// First / last entry time seen (ms).
    public var startedAt: Double?
    public var lastAt: Double?
    /// Relative to the audience's base dir ("owner-sessions/…md"); nil before the first record.
    public var file: String?
    public var record: SessionRecord?
    /// The transcript's session id (file-name-safe), the last clean branch and PR links (each passed the egress filter;
    /// the AI title is never stored).
    public var sessionId: String?
    public var branch: String?
    public var prs: [String]
    /// The newest queue event (pointer `at`, ms) already acted on.
    public var eventAt: Double?
    /// The size at which the transcript had no entry the reader (version `reader`) knows: warned once, read again only
    /// when it grows or the reader changes.
    public var unrecognised: Int?
    public var reader: Int?
    /// Past keepDays, or its project left the allowlist: the file was archived (`file` = "archive/…", under
    /// state/session-memory) or deleted and the record dropped (the offset stays, so a resumed old session continues
    /// where it was).
    public var archived: Bool
    /// The chunk the model failed on (its start offset), the failures there in a row, and `SessionMemoryState.distilled`
    /// at the first of them: after `SessionMemory.maxChunkFailures` it is skipped — once a distil succeeded since.
    public var failOffset: Int?
    public var failures: Int?
    public var failMark: Int?
    var extra: JSObject

    public init(transcript: String, project: String, cwd: String, offset: Int = 0) {
      self.transcript = transcript
      self.project = project
      self.cwd = cwd
      self.offset = offset
      prs = []
      archived = false
      extra = JSObject()
    }

    static let known: Set<String> = [
      "transcript", "project", "cwd", "offset", "startedAt", "lastAt", "file", "record", "sessionId", "branch", "prs", "eventAt",
      "unrecognised", "reader", "archived", "failOffset", "failures", "failMark",
    ]

    init(json v: JSONValue) {
      let r = RecordReader(v)
      self.init(transcript: r.string("transcript"), project: r.string("project"), cwd: r.string("cwd"), offset: r.int("offset"))
      startedAt = r.optNumber("startedAt")
      lastAt = r.optNumber("lastAt")
      file = r.optString("file")
      if let rec = r.o["record"], case .object = rec { record = SessionRecord(json: rec) }
      sessionId = r.optString("sessionId")
      branch = r.optString("branch")
      prs = r.strings("prs")
      eventAt = r.optNumber("eventAt")
      unrecognised = r.optInt("unrecognised")
      reader = r.optInt("reader")
      archived = r.bool("archived")
      failOffset = r.optInt("failOffset")
      failures = r.optInt("failures")
      failMark = r.optInt("failMark")
      extra = r.extra(Session.known)
    }

    var json: JSONValue {
      var w = RecordWriter()
      w.put("transcript", transcript)
      w.put("project", project)
      w.put("offset", offset)
      w.put("startedAt", startedAt)
      w.put("lastAt", lastAt)
      w.put("file", file)
      w.put("record", record?.json)
      w.put("cwd", cwd)
      w.put("sessionId", sessionId)
      w.put("branch", branch)
      w.put("prs", prs.isEmpty ? nil : prs)
      w.put("eventAt", eventAt)
      w.put("unrecognised", unrecognised)
      w.put("reader", reader)
      w.put("archived", archived ? true : nil)
      w.put("failOffset", failOffset)
      w.put("failures", failures)
      w.put("failMark", failMark)
      w.merge(extra)
      return w.json
    }
  }

  /// SEAMS L1: the app shows it. kind ∈ SessionMemory.WarningKind; count = problems in the pass that set it; at = ms.
  public struct Warning: Sendable, Equatable {
    public var kind: String
    public var count: Int
    public var at: Int
    public var json: JSONValue { ["kind": .string(kind), "count": .number(Double(count)), "at": .number(Double(at))] }
  }

  public var lastRunAt: Double = 0
  /// Transcripts not yet in the cursor count only when written since this (set at the first pass; `seed` moves it back).
  public var since: Double?
  /// Session key (the transcript's file name without .jsonl) → session, in insertion order.
  public var sessions: [(key: String, value: Session)] = []
  public var warning: Warning?
  /// Lines the egress filter dropped, by category (never their text).
  public var dropped: [(key: String, value: Int)] = []
  /// Distil runs that gave a record, ever (what proves the model works when a chunk keeps failing).
  public var distilled = 0
  /// Chunks given up after repeated failures (their lines are in no record).
  public var skipped = 0
  var extra = JSObject()

  public init() {}

  public static func == (a: SessionMemoryState, b: SessionMemoryState) -> Bool { JSONWriter.stringify(a.json) == JSONWriter.stringify(b.json) }

  public subscript(key: String) -> Session? {
    get { sessions.first { jsStrictEquals($0.key, key) }?.value }
    set {
      if let i = sessions.firstIndex(where: { jsStrictEquals($0.key, key) }) {
        if let newValue { sessions[i].value = newValue } else { sessions.remove(at: i) }
      } else if let newValue {
        sessions.append((key, newValue))
      }
    }
  }

  init(json v: JSONValue) {
    let r = RecordReader(v)
    lastRunAt = r.number("lastRunAt")
    since = r.optNumber("since")
    for (k, s) in r.o["sessions"]?.objectValue ?? JSObject() { sessions.append((k, Session(json: s))) }
    if case let .object(w)? = r.o["warning"] {
      let wr = RecordReader(.object(w))
      warning = Warning(kind: wr.string("kind"), count: wr.int("count"), at: wr.int("at"))
    }
    for (k, n) in r.o["dropped"]?.objectValue ?? JSObject() { dropped.append((k, Int(jsToNumber(n)))) }
    distilled = r.int("distilled")
    skipped = r.int("skipped")
    extra = r.extra(["v", "lastRunAt", "since", "sessions", "warning", "dropped", "distilled", "skipped"])
  }

  public var json: JSONValue {
    var o = JSObject()
    o["v"] = 1
    o["lastRunAt"] = .number(lastRunAt)
    if let since { o["since"] = .number(since) }
    var s = JSObject()
    for (k, v) in sessions { s[k] = v.json }
    o["sessions"] = .object(s)
    if let warning { o["warning"] = warning.json }
    if !dropped.isEmpty {
      var d = JSObject()
      for (k, n) in dropped { d[k] = .number(Double(n)) }
      o["dropped"] = .object(d)
    }
    if distilled > 0 { o["distilled"] = .number(Double(distilled)) }
    if skipped > 0 { o["skipped"] = .number(Double(skipped)) }
    for (k, v) in extra where o[k] == nil { o[k] = v }
    return .object(o)
  }
}

/// What one pass did (for the CLI and the tests).
public struct SessionPassResult: Sendable, Equatable {
  public enum Outcome: String, Sendable { case disabled, noProjects, notDue, busy, ran }
  public var outcome: Outcome
  /// Distill runs made.
  public var chunks = 0
  /// Session files written (relative to the base).
  public var written: [String] = []
  /// Problem kinds met (the warning).
  public var problems: [String] = []
  /// Lines the egress filter dropped, by category.
  public var dropped: [String: Int] = [:]
  public init(_ outcome: Outcome) { self.outcome = outcome }
}

@BotActor
public final class SessionMemory {
  /// The warning kinds (state/session-memory.json `warning.kind`).
  public enum WarningKind {
    /// A transcript (read from its start) with lines but no entry the reader knows: the format may have changed.
    public static let unrecognised = "unrecognised"
    /// The distill run failed or returned no usable record.
    public static let distillFailed = "distill-failed"
    /// A transcript, the queue or the projects dir could not be read.
    public static let readFailed = "read-failed"
    /// A record or the index could not be written.
    public static let writeFailed = "write-failed"
    /// A chunk the model failed on `maxChunkFailures` times (while other distils worked) was given up.
    public static let chunkSkipped = "chunk-skipped"
  }

  public let ctx: KnowledgeContext
  let text: any TextEngine
  let store: JsonStore
  /// The Claude Code transcripts root (<home>/.claude/projects by default).
  public let projectsDir: String
  /// Where its log lines go (default: the bot log, scope "sessions"). They carry kinds, counts and project labels only.
  let log: @Sendable (String) -> Void
  private var running = false
  /// Distill excerpt chunks: lines and UTF-16 units.
  nonisolated static let maxChunkLines = 200
  nonisolated static let maxChunkChars = 24_000
  /// Failures in a row on one chunk before it is given up.
  public nonisolated static let maxChunkFailures = 3

  public init(
    ctx: KnowledgeContext, text: any TextEngine, projectsDir: String? = nil, log: @escaping @Sendable (String) -> Void = { Log.write("sessions", $0) }
  ) {
    self.ctx = ctx
    self.text = text
    self.log = log
    self.projectsDir = projectsDir ?? ctx.claudeProjectsDir
    store = JsonStore("session-memory.json", dir: ctx.paths.stateDir) { ["v": 1, "lastRunAt": 0, "sessions": .object(JSObject())] }
  }

  var sm: Config.SessionMemory { ctx.cfg.sessionMemory }
  var roots: [String] { ctx.cfg.knowledge.chatDecisions?.projects ?? [] }
  /// Compaction summaries as RECAP lines (TranscriptReader): only while the knowledge folder is on and collects them.
  var recaps: Bool { ctx.cfg.hub.enabled && ctx.cfg.hub.collect.recaps }
  public func load() -> SessionMemoryState { SessionMemoryState(json: store.read()) }
  func save(_ s: SessionMemoryState) throws { try store.write(s.json) }

  /// Where records go for an audience.
  public func base(_ audience: Config.SessionMemory.Audience) -> String {
    audience == .answer ? ctx.knowledgeDir : JSPath.join(ctx.paths.stateDir, "session-memory")
  }
  public var baseDir: String { base(sm.audience) }
  public var indexFile: String { JSPath.join(baseDir, "owner-sessions.md") }
  /// The owner-only archive (whatever the audience): sessions past keepDays and those of de-allowlisted projects.
  public var archiveDir: String { JSPath.join(ctx.paths.stateDir, "session-memory", "archive") }

  /// The work project root `cwd` falls under, and its label (SessionProjects.workProject, home injected).
  func project(_ cwd: String) -> (label: String, root: String)? {
    for r in roots {
      if let label = SessionProjects.workProject(cwd: cwd, roots: [r], home: ctx.home) {
        return (label, JSPath.resolve([expandHome(r, home: ctx.home)], cwd: JSPath.currentDirectory()))
      }
    }
    return nil
  }

  private static let nonAlnum = JSRegex("[^A-Za-z0-9]", "g")

  /// Could this folder of ~/.claude/projects hold an allowlisted session? Claude Code names each folder after the
  /// session's cwd with every character but A–Z a–z 0–9 turned into "-" [verify]. Only a folder named exactly after an
  /// allowlisted root is opened (its transcripts are then still checked by cwd): one that merely starts with a root's
  /// name may be another project ("…-app" and "…-app-private"), and its transcripts are never read — not even their
  /// first lines. Sessions started in a folder below a root come through their SessionEnd/PreCompact pointer instead.
  func mayHold(_ folder: String) -> Bool {
    roots.contains { r in
      let root = JSPath.resolve([expandHome(r, home: ctx.home)], cwd: JSPath.currentDirectory())
      return jsStrictEquals(folder, Self.nonAlnum.replace(root, with: "-"))
    }
  }

  /// The bot's own runs are never importable: a session whose cwd is under the data root is skipped. Compared on the
  /// paths as given and with symlinks resolved, ignoring case and Unicode normalisation (as the Mac's volumes do).
  func ownRun(_ cwd: String) -> Bool {
    func forms(_ p: String) -> [String] {
      let a = JSPath.resolve([p], cwd: JSPath.currentDirectory())
      return [a, Self.realPath(a)].compactMap { $0 }.map { $0.precomposedStringWithCanonicalMapping.lowercased() }
    }
    let roots = forms(ctx.paths.dataRoot)
    return forms(cwd).contains { c in roots.contains { Knowledge.isUnder(c, $0) } }
  }

  /// Only a .jsonl file that really lies under the transcripts root (both with symlinks resolved) is read.
  func transcriptAllowed(_ path: String) -> Bool {
    guard jsEndsWith(path, ".jsonl"), let real = Self.realPath(path), jsEndsWith(real, ".jsonl"), let dir = Self.realPath(projectsDir) else { return false }
    return Knowledge.isUnder(real, dir) && !jsStrictEquals(real, dir)
  }

  /// realpath(3); nil when the path does not exist.
  nonisolated static func realPath(_ p: String) -> String? {
    guard let r = realpath(p, nil) else { return nil }
    defer { free(r) }
    return String(cString: r)
  }

  static func key(_ transcript: String) -> String {
    let b = JSPath.basename(transcript)
    return jsEndsWith(b, ".jsonl") ? jsSlice(b, 0, -6) : b
  }

  // MARK: the pass

  /// KnowledgeService.maybeRecordSessions: one pass when due; returns at once while a pass runs; never throws.
  public func maybeRun(secrets: [String]) async { _ = await run(secrets: secrets, force: false) }

  /// One pass (`force`: ignore intervalMin — the CLI's `run`).
  public func run(secrets: [String], force: Bool) async -> SessionPassResult {
    guard sm.enabled else { return SessionPassResult(.disabled) }
    guard !roots.isEmpty else {
      // No project is allowlisted any more: whatever was recorded leaves knowledge/ all the same (no model run).
      let stale = load().sessions.contains { !$0.value.archived && ($0.value.file != nil || $0.value.record != nil) }
        || FS.exists(JSPath.join(base(.answer), "owner-sessions", "archive"))
      if stale, !running, let lock = PassLock(JSPath.join(ctx.paths.stateDir, "session-memory.lock")) {
        defer { lock.release() }
        var pass = Pass(secrets: secrets, terms: ctx.privateTerms(), log: log)
        var st = load()
        relocate(&st, &pass)
        retire(&st, &pass)
        writeIndex(st, &pass)
      }
      return SessionPassResult(.noProjects)
    }
    if running { return SessionPassResult(.busy) }
    let now = ctx.clock.nowMs()
    if !force && Double(now) - load().lastRunAt < Double(sm.intervalMin * 60_000) { return SessionPassResult(.notDue) }
    running = true
    defer { running = false }
    guard let lock = PassLock(JSPath.join(ctx.paths.stateDir, "session-memory.lock")) else { return SessionPassResult(.busy) }
    defer { lock.release() }

    var pass = Pass(secrets: secrets, terms: ctx.privateTerms(), log: log)
    var st = load()
    st.lastRunAt = Double(now)
    if st.since == nil { st.since = Double(now) }
    do { try save(st) } catch { pass.problem(WarningKind.writeFailed, error) }

    relocate(&st, &pass)
    retire(&st, &pass)
    var budget = max(0, sm.maxChunksPerRun)
    for c in candidates(st, now: now, pass: &pass) {
      if budget <= 0 { break }
      let stop = await process(c, &st, &budget, &pass)
      if stop { break }
    }
    retain(&st, now: now, pass: &pass)
    writeIndex(st, &pass)

    for (k, n) in pass.dropped.sorted(by: { $0.key < $1.key }) {
      if let i = st.dropped.firstIndex(where: { $0.key == k }) { st.dropped[i].value += n } else { st.dropped.append((k, n)) }
    }
    if !pass.problems.isEmpty {
      st.warning = SessionMemoryState.Warning(kind: pass.problems[0], count: pass.problems.count, at: ctx.clock.nowMs())
    } else if pass.chunks > 0 {
      st.warning = nil
    }
    do { try save(st) } catch { log("상태 저장 실패: \(jsSlice(jsMessage(error), 0, 200))") }
    if !pass.dropped.isEmpty {
      log("걸러낸 줄: " + pass.dropped.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))
    }
    if pass.chunks > 0 || !pass.problems.isEmpty {
      log("작업 기록 \(pass.written.count)개 갱신 (요약 \(pass.chunks)회\(pass.problems.isEmpty ? "" : ", 문제 \(pass.problems.count)건: \(pass.problems[0])"))")
    }
    if pass.outside > 0 { log("기록 폴더 밖이거나 .jsonl이 아닌 대화 기록 \(pass.outside)개는 읽지 않음") }
    var result = SessionPassResult(.ran)
    result.chunks = pass.chunks
    result.written = pass.written
    result.problems = pass.problems
    result.dropped = pass.dropped
    return result
  }

  /// What one pass collects.
  struct Pass {
    let secrets: [String]
    let terms: [String]
    let log: @Sendable (String) -> Void
    var problems: [String] = []
    var dropped: [String: Int] = [:]
    var chunks = 0
    var written: [String] = []
    /// Unexplained distil failures (not a reply without a record) since the last run that answered: two stop the pass.
    var failedInARow = 0
    /// Candidates refused because they are not a .jsonl file under the transcripts root.
    var outside = 0

    mutating func problem(_ kind: String, _ error: (any Error)? = nil) {
      problems.append(kind)
      log("작업 기록 문제: \(kind)" + (error.map { " (\(jsSlice(jsMessage($0), 0, 160)))" } ?? ""))
    }

    /// The egress filter without counting (for metadata kept in the cursor).
    func isClean(_ text: String) -> Bool { Egress.problem(text, secrets: secrets, privateTerms: terms) == nil }

    /// The egress filter: false (and counted by category) when the text must not be written or sent.
    mutating func allowed(_ text: String) -> Bool {
      guard let p = Egress.problem(text, secrets: secrets, privateTerms: terms) else { return true }
      dropped[p, default: 0] += 1
      return false
    }
  }

  struct Candidate {
    var transcript: String
    var cwd: String?
    /// The newest queue event for it (ms), nil when found by the scans.
    var eventAt: Double?
  }

  /// The queue (read only), then the sessions in the cursor, then the idle scan; one entry per transcript.
  func candidates(_ st: SessionMemoryState, now: Int, pass: inout Pass) -> [Candidate] {
    var order: [JSKey] = []
    var byPath: [JSKey: Candidate] = [:]
    func add(_ c: Candidate) {
      let k = JSKey(c.transcript)
      if var cur = byPath[k] {
        if let cwd = c.cwd { cur.cwd = cwd }
        if let e = c.eventAt { cur.eventAt = max(cur.eventAt ?? e, e) }
        byPath[k] = cur
      } else {
        order.append(k)
        byPath[k] = c
      }
    }
    let queue = ctx.paths.claudeSessionsQueue
    if FS.exists(queue) {
      do {
        for l in jsSplit(try FS.readText(queue), "\n") where !l.isEmpty {
          guard let p = SessionPointer(line: l) else { continue }
          add(Candidate(transcript: p.transcriptPath, cwd: p.cwd, eventAt: p.at.map { Double($0) * 1000 }))
        }
      } catch {
        pass.problem(WarningKind.readFailed, error)
      }
    }
    for (_, s) in st.sessions where !s.transcript.isEmpty { add(Candidate(transcript: s.transcript, cwd: s.cwd.isEmpty ? nil : s.cwd)) }
    if FS.exists(projectsDir) {
      do {
        for dir in try Knowledge.readdir(projectsDir) where mayHold(dir) {
          let full = JSPath.join(projectsDir, dir)
          guard (try? FS.stat(full))?.isDirectory == true else { continue }
          for f in try Knowledge.readdir(full) where jsEndsWith(f, ".jsonl") {
            add(Candidate(transcript: JSPath.join(full, f)))
          }
        }
      } catch {
        pass.problem(WarningKind.readFailed, error)
      }
    }
    let idleBefore = Double(now - sm.idleMin * 60_000)
    let since = st.since ?? Double(now)
    var outside = 0
    let found: [Candidate] = order.compactMap { k in
      let c = byPath[k]!
      guard transcriptAllowed(c.transcript) else {
        outside += 1
        return nil
      }
      guard let stat = try? FS.stat(c.transcript), !stat.isDirectory else { return nil }
      let known = st[Self.key(c.transcript)]
      if stat.size == (known?.offset ?? 0) { return nil }  // nothing new (a smaller size: replaced, read again)
      if let k = known, k.unrecognised == stat.size, k.reader == TranscriptReader.version { return nil }  // warned already
      if known == nil && stat.mtimeMs < since { return nil }  // written before session memory was on (see `seed`)
      let event = (c.eventAt ?? -1) > (known?.eventAt ?? -1)
      if !event && stat.mtimeMs > idleBefore { return nil }  // still active and no SessionEnd/PreCompact yet
      return c
    }
    pass.outside += outside
    // Sessions waiting on a failed chunk go last: fresh work first, so a distil that works can show it is the chunk.
    let failing: (Candidate) -> Bool = { (st[Self.key($0.transcript)]?.failures ?? 0) > 0 }
    return found.filter { !failing($0) } + found.filter(failing)
  }

  /// Reads, distils and writes one session. True = stop the pass (the model failed: try again next time).
  func process(_ c: Candidate, _ st: inout SessionMemoryState, _ budget: inout Int, _ pass: inout Pass) async -> Bool {
    let key = Self.key(c.transcript)
    var cwd = c.cwd ?? st[key]?.cwd ?? ""
    if cwd.isEmpty { cwd = (try? ChatDecisions.headCwd(c.transcript)) ?? "" }
    guard !cwd.isEmpty, let (label, root) = project(cwd), !ownRun(cwd) else { return false }
    var s = st[key] ?? SessionMemoryState.Session(transcript: c.transcript, project: label, cwd: cwd)
    if s.archived {  // a resumed old session: a new record from here on
      s.archived = false
      s.file = nil
      s.record = nil
      s.startedAt = nil
    }
    s.project = label
    s.cwd = cwd
    let read: (lines: [Knowledge.Line], end: Int)
    do { read = try Knowledge.readNewLines(c.transcript, offset: s.offset) } catch {
      pass.problem(WarningKind.readFailed, error)
      return false
    }
    /// The queue event counts as handled only once everything it announced was read (a failure or a budget cut keeps
    /// it pending, so the next pass continues even while the session is still active).
    func handled() { if let e = c.eventAt { s.eventAt = max(s.eventAt ?? e, e) } }
    if read.lines.isEmpty {
      if read.end != s.offset || st[key] != nil {
        s.offset = read.end
        handled()
        commit(&st, key, s, &pass)
      }
      return false
    }
    let fromStart = s.offset == 0 || s.offset > read.end
    let ex = TranscriptReader.read(read.lines, end: read.end, root: root, cwd: cwd, timeZone: ctx.timeZone, recaps: recaps)
    if ex.recognised == 0 {
      if fromStart {
        // A file with no recognised entries: warn once and write no record. The cursor remembers the size and the reader
        // version, so it is read again only when it grows or the reader learns new shapes.
        pass.problem(WarningKind.unrecognised)
        s.offset = 0
        s.unrecognised = read.end
        s.reader = TranscriptReader.version
        commit(&st, key, s, &pass)
        return false
      }
      s.offset = read.end
      handled()
      commit(&st, key, s, &pass)
      return false
    }
    s.unrecognised = nil
    s.reader = nil
    // Metadata kept in the cursor passes the egress filter too (the AI title is never kept).
    if s.sessionId == nil, let id = ex.sessionId.map({ jsSlice(SessionRecordText.safe($0), 0, 64) }), pass.isClean(id) { s.sessionId = id }
    if let b = ex.branches.last(where: { pass.isClean($0) }) { s.branch = jsSlice(Knowledge.collapse(b), 0, 100) }
    for p in ex.prs where pass.isClean(p) && !s.prs.contains(where: { jsStrictEquals($0, p) }) { s.prs.append(p) }
    if let f = ex.firstAt { s.startedAt = s.startedAt.map { min($0, f) } ?? f }
    if let l = ex.lastAt { s.lastAt = s.lastAt.map { max($0, l) } ?? l }

    let kept = ex.lines.filter { pass.allowed($0.text) }
    if kept.isEmpty {
      s.offset = read.end
      handled()
      commit(&st, key, s, &pass)
      return false
    }
    let parts = Self.chunks(kept)
    var done = 0
    for part in parts {
      if budget <= 0 { break }
      let start = s.offset
      var record: SessionRecord?
      var failure: (any Error)?
      do {
        record = try await distill(existing: s.record, project: label, lines: part.map(\.text))
      } catch {
        if Self.isGlobal(error) {
          // The model cannot run at all: nothing about this chunk. Stop the pass; the chunk is not counted against.
          pass.problem(WarningKind.distillFailed, error)
          commit(&st, key, s, &pass)
          return true
        }
        failure = error
      }
      budget -= 1
      pass.chunks += 1
      guard let record else {
        // The model answered, just not with a record (none came back, or no structured_output): that is this chunk.
        // Anything else (a time limit, an exit, an error result) may be the model failing for everyone.
        let answered = failure.map(Self.answeredWithoutRecord) ?? true
        pass.problem(WarningKind.distillFailed, failure)
        pass.failedInARow = answered ? 0 : pass.failedInARow + 1
        if s.failOffset == start {
          s.failures = (s.failures ?? 0) + 1
        } else {
          s.failOffset = start
          s.failures = 1
          s.failMark = st.distilled
        }
        if (s.failures ?? 0) >= Self.maxChunkFailures, answered || st.distilled > (s.failMark ?? 0) {
          // It fails on its own (the model answers, or distils elsewhere worked since its first failure): give it up.
          pass.problem(WarningKind.chunkSkipped)
          st.skipped += 1
          s.offset = part[part.count - 1].end
          s.failOffset = nil
          s.failures = nil
          s.failMark = nil
          done += 1
          commit(&st, key, s, &pass)
          continue
        }
        commit(&st, key, s, &pass)
        // Other sessions go on; two unexplained failures in a row (nothing answered between) look like the model.
        return pass.failedInARow >= 2
      }
      pass.failedInARow = 0
      st.distilled += 1
      s.failOffset = nil
      s.failures = nil
      s.failMark = nil
      s.record = clean(record, &pass)
      s.offset = part[part.count - 1].end
      done += 1
      write(&s, key: key, st, &pass)
      commit(&st, key, s, &pass)
    }
    if done == parts.count {
      s.offset = read.end
      handled()
      commit(&st, key, s, &pass)
    }
    return false
  }

  /// Errors that say nothing about a chunk: no claude to start, or the role refused (config).
  nonisolated static func isGlobal(_ e: any Error) -> Bool { e is ProcessError || e is RoleRefused }

  /// The run finished and the model answered, only without the structured record (ClaudeBackend's own message).
  nonisolated static func answeredWithoutRecord(_ e: any Error) -> Bool {
    jsStrictEquals(jsMessage(e), "claude: no structured_output for --json-schema")
  }

  func commit(_ st: inout SessionMemoryState, _ key: String, _ s: SessionMemoryState.Session, _ pass: inout Pass) {
    st[key] = s
    do { try save(st) } catch { pass.problem(WarningKind.writeFailed, error) }
  }

  /// Excerpt lines in chunks of about 200 lines / 24,000 UTF-16 units, never splitting a group of lines that share an
  /// offset (a chunk's last offset is where the next pass may resume).
  public nonisolated static func chunks(_ lines: [Knowledge.Line]) -> [[Knowledge.Line]] {
    var out: [[Knowledge.Line]] = []
    var cur: [Knowledge.Line] = []
    var size = 0
    for l in lines {
      let n = jsLength(l.text)
      if !cur.isEmpty && l.end != cur[cur.count - 1].end && (cur.count >= maxChunkLines || size + n > maxChunkChars) {
        out.append(cur)
        cur = []
        size = 0
      }
      cur.append(l)
      size += n
    }
    if !cur.isEmpty { out.append(cur) }
    return out
  }

  /// One tool-less distill run: the existing record + new lines → the full updated record (capped), nil when the reply
  /// is not a record.
  func distill(existing: SessionRecord?, project: String, lines: [String]) async throws -> SessionRecord? {
    let r = try await text.run(
      TextRequest(
        prompt: SessionRecordText.prompt(existing: existing, project: project, lines: lines, record: sm.record),
        system: try ctx.persona.render(SessionRecordText.template), model: sm.model, timeoutSec: 300, schema: SessionRecord.jsonSchema))
    if let v = r.structured, case .object = v { return SessionRecord(json: v).capped() }
    if let v = try? JSONParser.parse(jsTrim(r.text)), case .object = v { return SessionRecord(json: v).capped() }
    return nil
  }

  /// The record as it may be stored and re-sent: the switched-off sections emptied, every item that fails the egress
  /// filter dropped (a failing title emptied: the file falls back to a generic one).
  func clean(_ r: SessionRecord, _ pass: inout Pass) -> SessionRecord {
    var out = r
    if !jsTrim(r.title).isEmpty && !pass.allowed(r.title) { out.title = "" }
    out.decisions = sm.record.decisions ? r.decisions.filter { pass.allowed(SessionRecordText.decisionLine($0)) } : []
    out.results = sm.record.results ? r.results.filter { pass.allowed(SessionRecordText.resultLine($0)) } : []
    out.process = sm.record.process ? r.process.filter { pass.allowed($0) } : []
    out.open = r.open.filter { pass.allowed($0) }
    return out
  }

  /// Writes a session's file (0600), naming it on first write: by the transcript's own id (Claude Code names transcripts
  /// <session id>.jsonl), "-2", "-3"… when another session already has the name.
  func write(_ s: inout SessionMemoryState.Session, key: String, _ st: SessionMemoryState, _ pass: inout Pass) {
    guard let record = s.record else { return }
    let sid = s.sessionId ?? key
    let rel: String
    if let f = s.file {
      rel = f
    } else {
      let first = SessionRecordText.fileName(startedAt: s.startedAt ?? Double(ctx.clock.nowMs()), project: s.project, sessionId: key, timeZone: ctx.timeZone)
      var name = first
      var n = 2
      while st.sessions.contains(where: { !jsStrictEquals($0.key, key) && jsStrictEquals($0.value.file ?? "", name) }) {
        name = jsSlice(first, 0, -3) + "-\(n).md"
        n += 1
      }
      rel = name
    }
    s.file = rel
    let meta = SessionRecordText.Meta(project: s.project, sessionId: sid, startedAt: s.startedAt, lastAt: s.lastAt, branch: s.branch, prs: s.prs)
    var p = pass
    let body = SessionRecordText.file(record, meta: meta, timeZone: ctx.timeZone) { p.allowed($0) }
    pass = p
    do {
      let path = JSPath.join(baseDir, rel)
      try FS.mkdirp(JSPath.dirname(path), mode: 0o700)
      if try Knowledge.writeIfChanged(path, body, mode: 0o600) { pass.written.append(rel) }
    } catch {
      pass.problem(WarningKind.writeFailed, error)
    }
  }

  /// Retention: files of sessions last active more than keepDays ago are archived (state/session-memory/archive/…, owner
  /// only) or deleted; their records are dropped (the offset stays). Tombstones of vanished transcripts are forgotten.
  func retain(_ st: inout SessionMemoryState, now: Int, pass: inout Pass) {
    let cutoff = Double(now) - Double(sm.keepDays) * 86_400_000
    var changed = false
    for i in st.sessions.indices {
      var s = st.sessions[i].value
      guard !s.archived, let rel = s.file, (s.lastAt ?? s.startedAt ?? Double(now)) < cutoff else { continue }
      let from = JSPath.join(baseDir, rel)
      if sm.retention == .archive {
        do {
          s.file = FS.exists(from) ? try archive(from, Self.archiveSub(rel)) : nil
        } catch {
          pass.problem(WarningKind.writeFailed, error)
          continue
        }
      } else {
        FS.rm(from)
        s.file = nil
      }
      s.archived = true
      s.record = nil
      st.sessions[i].value = s
      changed = true
    }
    let before = st.sessions.count
    st.sessions.removeAll { $0.value.archived && !FS.exists($0.value.transcript) }
    if changed || before != st.sessions.count {
      do { try save(st) } catch { pass.problem(WarningKind.writeFailed, error) }
    }
  }

  /// The index (newest first, keepSessions lines), egress-checked line by line. A session whose project left the
  /// allowlist is no longer listed (its file stays until retention).
  func writeIndex(_ st: SessionMemoryState, _ pass: inout Pass) {
    let live = st.sessions.map(\.value).filter { !$0.archived && $0.file != nil && $0.record != nil && project($0.cwd) != nil }
    let sorted = live.jsSorted { a, b in
      let x = a.startedAt ?? -.infinity
      let y = b.startedAt ?? -.infinity
      if x != y { return x > y ? -1 : 1 }
      return Double(-jsCompare(a.file ?? "", b.file ?? ""))
    }
    var lines: [String] = []
    for s in sorted {
      if lines.count >= sm.keepSessions { break }
      let r = s.record!
      let title = jsTrim(r.title).isEmpty ? SessionRecordText.fallbackTitle(s.project) : r.title
      let l = SessionRecordText.indexLine(
        day: SessionRecordText.day(s.startedAt ?? 0, ctx.timeZone), project: s.project, title: title, decisions: r.decisions.count,
        results: r.results.count, file: s.file!)
      if pass.allowed(l) { lines.append(l) }
    }
    if lines.isEmpty && !FS.exists(indexFile) { return }
    do {
      try FS.mkdirp(baseDir, mode: 0o700)
      try Knowledge.writeIfChanged(indexFile, SessionRecordText.index(name: ctx.token("name"), lines: lines), mode: 0o600)
    } catch {
      pass.problem(WarningKind.writeFailed, error)
    }
  }

  /// Audience switched: the records move to the new base (answer ↔ owner) and the other index is removed, so "owner"
  /// leaves nothing under knowledge/. Archives an earlier version kept in <base>/owner-sessions/archive/ (under
  /// knowledge/: answer material) move to the owner-only archive first.
  func relocate(_ st: inout SessionMemoryState, _ pass: inout Pass) {
    let oldPrefix = "owner-sessions/archive/"
    var moved = false
    for b in [base(.answer), base(.owner)] {
      let old = JSPath.join(b, "owner-sessions", "archive")
      guard FS.exists(old) else { continue }
      do {
        for i in st.sessions.indices {
          guard let f = st.sessions[i].value.file, jsStartsWith(f, oldPrefix), FS.exists(JSPath.join(b, f)) else { continue }
          st.sessions[i].value.file = try archive(JSPath.join(b, f), jsSlice(f, jsLength(oldPrefix)))
        }
        try Self.moveTree(old, archiveDir, unique: true)
        FS.rm(old, recursive: true)
        moved = true
      } catch {
        pass.problem(WarningKind.writeFailed, error)
      }
    }
    if moved {
      do { try save(st) } catch { pass.problem(WarningKind.writeFailed, error) }
    }
    let other = base(sm.audience == .answer ? .owner : .answer)
    let from = JSPath.join(other, "owner-sessions")
    if FS.exists(from) {
      do {
        try Self.moveTree(from, JSPath.join(baseDir, "owner-sessions"))
        FS.rm(from, recursive: true)
      } catch {
        pass.problem(WarningKind.writeFailed, error)
      }
    }
    FS.rm(JSPath.join(other, "owner-sessions.md"))
  }

  /// Moves every file under `from` to the same place under `to` (directories created 0700); `unique`: a name already
  /// taken there gets "-2", "-3"… instead of replacing that file.
  static func moveTree(_ from: String, _ to: String, unique: Bool = false) throws {
    for name in try Knowledge.readdir(from) {
      let a = JSPath.join(from, name)
      let b = JSPath.join(to, name)
      if try FS.stat(a).isDirectory {
        try moveTree(a, b, unique: unique)
      } else {
        try FS.mkdirp(to, mode: 0o700)
        try FS.rename(a, unique ? JSPath.join(to, freeName(name, in: to)) : b)
      }
    }
  }

  /// `name`, or "<stem>-2<ext>", "-3"… — the first one not taken in `dir`.
  static func freeName(_ name: String, in dir: String) -> String {
    let ext = JSPath.extname(name)
    let stem = jsSlice(name, 0, jsLength(name) - jsLength(ext))
    var candidate = name
    var n = 2
    while FS.exists(JSPath.join(dir, candidate)) {
      candidate = "\(stem)-\(n)\(ext)"
      n += 1
    }
    return candidate
  }

  /// "owner-sessions/2026-01/x.md" → "2026-01/x.md" (where it goes under the archive).
  static func archiveSub(_ rel: String) -> String {
    jsStartsWith(rel, "owner-sessions/") ? jsSlice(rel, jsLength("owner-sessions/")) : JSPath.basename(rel)
  }

  /// Moves a record file into the owner-only archive (a free name when taken) → its path relative to
  /// state/session-memory ("archive/…").
  func archive(_ from: String, _ sub: String) throws -> String {
    let dir = JSPath.dirname(JSPath.join(archiveDir, sub))
    try FS.mkdirp(dir, mode: 0o700)
    let name = Self.freeName(JSPath.basename(sub), in: dir)
    try FS.rename(from, JSPath.join(dir, name))
    return JSPath.relative(JSPath.dirname(archiveDir), JSPath.join(dir, name))
  }

  /// A project taken off the allowlist: its sessions' files leave the records (under knowledge/ they are answer
  /// material) for the owner-only archive and their records are dropped — at every pass, whatever their age.
  func retire(_ st: inout SessionMemoryState, _ pass: inout Pass) {
    var changed = false
    for i in st.sessions.indices {
      var s = st.sessions[i].value
      guard !s.archived, s.file != nil || s.record != nil, project(s.cwd) == nil else { continue }
      if let rel = s.file {
        let from = JSPath.join(baseDir, rel)
        do {
          s.file = FS.exists(from) ? try archive(from, Self.archiveSub(rel)) : nil
        } catch {
          pass.problem(WarningKind.writeFailed, error)
          continue
        }
      }
      s.archived = true
      s.record = nil
      st.sessions[i].value = s
      changed = true
    }
    if changed {
      do { try save(st) } catch { pass.problem(WarningKind.writeFailed, error) }
    }
  }

  // MARK: CLI

  /// `session-memory seed`: the one-time catch-up — moves `since` back to keepDays ago, so allowlisted transcripts
  /// written since then are picked up by the next passes (within maxChunksPerRun each). Returns how many there are.
  public func seed() throws -> Int {
    guard let lock = PassLock(JSPath.join(ctx.paths.stateDir, "session-memory.lock")) else { throw BotError("다른 회차가 실행 중이에요") }
    defer { lock.release() }
    var st = load()
    let back = Double(ctx.clock.nowMs()) - Double(sm.keepDays) * 86_400_000
    st.since = min(st.since ?? back, back)
    try save(st)
    var n = 0
    guard FS.exists(projectsDir) else { return 0 }
    for dir in try Knowledge.readdir(projectsDir) where mayHold(dir) {
      let full = JSPath.join(projectsDir, dir)
      guard (try? FS.stat(full))?.isDirectory == true else { continue }
      for f in try Knowledge.readdir(full) where jsEndsWith(f, ".jsonl") {
        let file = JSPath.join(full, f)
        guard transcriptAllowed(file), let stat = try? FS.stat(file), stat.mtimeMs >= back else { continue }
        let cwd = (try? ChatDecisions.headCwd(file)) ?? ""
        if !cwd.isEmpty, project(cwd) != nil, !ownRun(cwd) { n += 1 }
      }
    }
    return n
  }

  /// `session-memory dry <transcript> <cwd>`: what one session would give, writing nothing. With `excerptOnly` no model
  /// run (the excerpt lines that would be sent).
  public func dry(transcript: String, cwd: String, excerptOnly: Bool, secrets: [String]) async throws -> String {
    guard let (label, root) = project(cwd) else { return "project=(업무 프로젝트 아님 → 건너뜀)" }
    if ownRun(cwd) { return "project=\(label) · 봇 자신의 실행 (데이터 폴더 아래) → 건너뜀" }
    let (lines, end) = try Knowledge.readNewLines(transcript, offset: 0)
    let ex = TranscriptReader.read(lines, end: end, root: root, cwd: cwd, timeZone: ctx.timeZone, recaps: recaps)
    var pass = Pass(secrets: secrets, terms: ctx.privateTerms(), log: log)
    let kept = ex.lines.filter { pass.allowed($0.text) }
    var out = "project=\(label) · 항목 \(ex.recognised)개 (모르는 줄 \(ex.unrecognised)개) · 발췌 \(kept.count)줄"
    if !pass.dropped.isEmpty { out += " · 걸러냄 " + pass.dropped.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ") }
    if excerptOnly || kept.isEmpty { return out + (kept.isEmpty ? "" : "\n\n" + kept.map(\.text).joined(separator: "\n")) }
    var record: SessionRecord?
    for part in Self.chunks(kept) {
      guard let r = try await distill(existing: record, project: label, lines: part.map(\.text)) else { return out + "\n(요약 결과가 기록 형식이 아님)" }
      record = clean(r, &pass)
    }
    let sid = ex.sessionId ?? Self.key(transcript)
    let meta = SessionRecordText.Meta(project: label, sessionId: sid, startedAt: ex.firstAt, lastAt: ex.lastAt, branch: ex.gitBranch, prs: ex.prs)
    return out + "\n\n" + SessionRecordText.file(record ?? SessionRecord(title: ""), meta: meta, timeZone: ctx.timeZone) { pass.allowed($0) }
  }

  /// `session-memory status`: the settings and the cursor, no content.
  public func status() -> String {
    let st = load()
    func when(_ ms: Double?) -> String { ms.flatMap { $0 > 0 ? jsISOString($0) : nil } ?? "-" }
    let live = st.sessions.filter { !$0.value.archived && $0.value.file != nil }.count
    let archived = st.sessions.filter { $0.value.archived }.count
    var lines = [
      "enabled=\(sm.enabled) · audience=\(sm.audience.rawValue) · projects=\(roots.count) · record=" + [
        sm.record.decisions ? "decisions" : nil, sm.record.results ? "results" : nil, sm.record.process ? "process" : nil,
      ].compactMap { $0 }.joined(separator: ","),
      "lastRunAt=\(when(st.lastRunAt)) · since=\(when(st.since)) · sessions=\(st.sessions.count) (기록 \(live), 보관 \(archived))",
      "records=\(baseDir)",
    ]
    if let w = st.warning { lines.append("warning=\(w.kind) ×\(w.count) at \(jsISOString(w.at))") }
    if !st.dropped.isEmpty { lines.append("dropped=" + st.dropped.map { "\($0.key) \($0.value)" }.joined(separator: ", ")) }
    return lines.joined(separator: "\n")
  }
}

/// An advisory lock (flock) on state/session-memory.lock: one pass at a time across processes (bot and CLI).
final class PassLock {
  private let fd: Int32

  init?(_ file: String) {
    let fd = open(file, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    if fd < 0 { return nil }
    if flock(fd, LOCK_EX | LOCK_NB) != 0 {
      close(fd)
      return nil
    }
    self.fd = fd
  }

  func release() {
    flock(fd, LOCK_UN)
    close(fd)
  }
}
