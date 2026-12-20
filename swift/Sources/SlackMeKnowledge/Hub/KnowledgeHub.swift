// Agent H (private/knowledge-hub/PLAN.md §3.1, §10): the knowledge folder pass. It keeps two trees:
//   the owner's folder (hub.dir) — for Claude Code and the SessionStart pointer, never read by Slack answers:
//     <label>/decisions.md, sessions/ (mirror, audience "answer" only), memory/, dual-brain.md, plans/, notes/,
//     INDEX.md; INDEX.md and _team/slack-decisions.md at its root. D's summaries (docs/) and the owner's own files are
//     never written or removed here; the owner's files are listed by NAME only (never read).
//   the answer copy knowledge/hub/ (HubLayout.answerRoot) — bot-owned, the only part answer runs read: the vetted
//     memory notes, dual-brain, plans and notes, D's summaries whose meta.json says done (re-checked every pass), and
//     INDEX files that LINK to what knowledge/ already holds (owner-chat-decisions.md, owner-sessions/, decisions.md,
//     owner-notes/) instead of copying it. It is exact: anything else in it is removed.
// Every pass re-filters everything: each copy passes the egress filter (known secrets + PRIVATE_TERMS, NFC) as a whole
// with its path, each generated line on its own; every source and its folder must resolve (realpath) under its
// project root or Claude memory folder. Off or a refused location: the answer copy goes at once (every tick until it
// is gone), the owner's folder is left as it is. Cadence hub.intervalMin; a change of the folder switch, the location
// verdict, the session audience or state/docs, and a new process run a pass at once. Never overlapping (an in-process
// flag + state/hub.lock), never throwing.
import Foundation
import SlackMeKit

/// What one pass did.
public struct HubPassResult: Sendable, Equatable {
  public enum Outcome: String, Sendable { case disabled, notDue, busy, refused, ran }
  public var outcome: Outcome
  /// The owner's folder (expanded), when its location was usable.
  public var root: String?
  /// HubLayout.check's refusal or caution.
  public var location: String?
  /// The project folders built.
  public var projects: [String] = []
  /// The owner's folder: files written (changed) and removed, relative to it.
  public var written: [String] = []
  public var removed: [String] = []
  /// The answer copy: files written (changed) and removed, relative to it.
  public var answerWritten: [String] = []
  public var answerRemoved: [String] = []
  /// Sources skipped and lines dropped, by category (never their text).
  public var skipped: [String: Int] = [:]
  public var warnings: [String] = []
  public init(_ outcome: Outcome) { self.outcome = outcome }
}

@BotActor
public final class KnowledgeHub {
  public let ctx: KnowledgeContext
  /// Claude Code's transcripts root (<home>/.claude/projects by default): each project's memory folder is under it.
  public let projectsDir: String
  let store: JsonStore
  /// Where its log lines go (default: the bot log, scope "hub"): counts, verdicts and error codes, never paths or content.
  let log: @Sendable (String) -> Void
  /// HubLayout.check (hub, home, data root, work-project roots); tests inject one that accepts their temp dirs.
  let locate: @Sendable (Config.Hub, String, String, [String]) -> HubLayout.Check
  private var running = false
  /// The first call in this process runs a pass at once: a restart is when PRIVATE_TERMS or the config change.
  private var ranThisProcess = false

  /// Size caps per source file (bytes): a larger one is skipped ("too-large").
  public nonisolated static let maxMemoryBytes = 64 << 10
  public nonisolated static let maxPlanBytes = 256 << 10
  public nonisolated static let maxNotesBytes = 128 << 10
  public nonisolated static let maxDualBrainBytes = 256 << 10
  public nonisolated static let maxSessionBytes = 256 << 10
  public nonisolated static let maxTeamBytes = 1 << 20
  public nonisolated static let maxSummaryBytes = 1 << 20
  nonisolated static let maxChatBytes = 8 << 20
  nonisolated static let maxMetaBytes = 256 << 10

  public convenience init(ctx: KnowledgeContext, projectsDir: String? = nil) {
    self.init(
      ctx: ctx, projectsDir: projectsDir, log: { Log.write("hub", $0) },
      locate: { HubLayout.check($0, home: $1, dataRoot: $2, projectRoots: $3) })
  }

  /// With its own log and location verdict (tests: temp dirs are where HubLayout.check refuses).
  public init(
    ctx: KnowledgeContext, projectsDir: String?, log: @escaping @Sendable (String) -> Void,
    locate: @escaping @Sendable (Config.Hub, String, String, [String]) -> HubLayout.Check
  ) {
    self.ctx = ctx
    self.projectsDir = projectsDir ?? ctx.claudeProjectsDir
    self.log = log
    self.locate = locate
    store = JsonStore("hub.json", dir: ctx.paths.stateDir) { ["v": 1, "lastRunAt": 0] }
  }

  var hub: Config.Hub { ctx.cfg.hub }
  var roots: [String] { ctx.cfg.knowledge.chatDecisions?.projects ?? [] }
  /// The bot-owned copy Slack answers read: <workspace>/knowledge/hub/.
  public var answerRoot: String { HubLayout.answerRoot(knowledgeDir: ctx.knowledgeDir) }
  public func load() -> HubState { HubState(json: store.read()) }
  func save(_ s: HubState) throws { try store.write(s.json) }

  /// The verdict on hub.dir now.
  public func locationVerdict() -> HubLayout.Check { locate(hub, ctx.home, ctx.paths.dataRoot, roots) }

  // MARK: the pass

  /// KnowledgeService.maybeBuildHub (every tick, the folder on or off): the stand-down or one pass when due; returns
  /// at once while a pass runs; never throws.
  public func maybeRun(secrets: [String]) async { _ = await run(secrets: secrets, force: false) }

  /// One pass (`force`: ignore intervalMin — the CLI's `hub run`).
  public func run(secrets: [String], force: Bool) async -> HubPassResult {
    if running { return HubPassResult(.busy) }
    let st0 = load()
    let holds = !st0.answerManifest.isEmpty || HubFolder.lstat(answerRoot) != nil
    guard hub.enabled else { return standDown(.disabled, why: nil, st0, holds: holds) }
    let now = ctx.clock.nowMs()
    let audience = ctx.cfg.sessionMemory.audience.rawValue
    let mark = docsMark()
    let due =
      force || !ranThisProcess || st0.enabled == false || st0.verdict == "refuse" || st0.audience != audience || st0.docsMark != mark
      || st0.lastRunAt > Double(now) || Double(now) - st0.lastRunAt >= Double(hub.intervalMin * 60_000)
    if !due && !holds { return HubPassResult(.notDue) }
    let verdict = locationVerdict()
    guard verdict.usable, let root = HubLayout.root(hub, home: ctx.home) else {
      return standDown(.refused, why: Self.message(verdict) ?? "폴더 위치를 쓸 수 없어요", st0, holds: holds)
    }
    if !due { return HubPassResult(.notDue) }
    running = true
    defer { running = false }
    guard let lock = PassLock(JSPath.join(ctx.paths.stateDir, "hub.lock")) else { return HubPassResult(.busy) }
    defer { lock.release() }
    ranThisProcess = true

    var st = load()
    st.lastRunAt = Double(now)
    st.enabled = true
    st.audience = audience
    st.docsMark = mark
    if let prev = st.dir, prev != root, !st.previousDirs.contains(prev) { st.previousDirs.append(prev) }
    st.previousDirs.removeAll { $0 == root }
    st.dir = root
    st.verdict = verdict == .ok ? "ok" : "warn"
    st.message = Self.message(verdict)

    var pass = Pass(secrets: secrets, terms: ctx.privateTerms())
    if let w = Self.message(verdict) { pass.warn(w) }
    let plan = gather(&pass)
    var works = plan.projects
    var ownerRoot: String?
    do {
      try HubFolder.makeRoot(root)
      ownerRoot = root
      works = syncOwner(root: root, plan, &st, &pass)
    } catch {
      pass.warn("지식 폴더를 만들지 못했어요")
      log("지식 폴더를 만들지 못함 (\(Self.errorKind(error)))")
    }
    let answer = syncAnswer(ownerRoot: ownerRoot, plan, &st, &pass)

    st.projects = works.map { ($0.label, $0.counts) }
    st.skipped = pass.skipped.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    st.warnings = pass.warnings
    do { try save(st) } catch { log("상태 저장 실패 (\(Self.errorKind(error)))") }
    let changed = !pass.written.isEmpty || !pass.removed.isEmpty || !answer.written.isEmpty || !answer.removed.isEmpty
    if changed || !pass.skipped.isEmpty || !pass.warnings.isEmpty {
      var line = "지식 폴더 정리: 프로젝트 \(works.count)개 · 갱신 \(pass.written.count) · 정리 \(pass.removed.count)"
      line += " · 답변용 사본 갱신 \(answer.written.count) · 정리 \(answer.removed.count)"
      if !pass.skipped.isEmpty { line += " · 건너뜀 " + pass.skipped.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ") }
      if !pass.warnings.isEmpty { line += " · 경고 \(pass.warnings.count)" }
      log(line)
    }
    var r = HubPassResult(.ran)
    r.root = root
    r.location = Self.message(verdict)
    r.projects = works.map(\.label)
    r.written = pass.written
    r.removed = pass.removed
    r.answerWritten = answer.written
    r.answerRemoved = answer.removed
    r.skipped = pass.skipped
    r.warnings = pass.warnings
    return r
  }

  /// The folder is off or its location refused: the answer copy goes at once (every call until it is gone), the
  /// owner's folder is left as it is. State is written only when something changed (this runs every tick).
  func standDown(_ outcome: HubPassResult.Outcome, why: String?, _ st0: HubState, holds: Bool) -> HubPassResult {
    var r = HubPassResult(outcome)
    r.location = why
    if let why { r.warnings = [why] }
    let audience = ctx.cfg.sessionMemory.audience.rawValue
    let record =
      outcome == .disabled
      ? st0.enabled == true : (st0.verdict != "refuse" || st0.message != why || st0.enabled == false || st0.audience != audience)
    if !holds && !record { return r }
    guard let lock = PassLock(JSPath.join(ctx.paths.stateDir, "hub.lock")) else { return HubPassResult(.busy) }
    defer { lock.release() }
    var st = load()
    var removed: [String] = []
    if holds {
      removed = HubFolder.clear(answerRoot)
      st.setAnswerFiles([:])
      st.answerProjects = []
      st.answerTeamDocs = 0
    }
    if outcome == .disabled {
      st.enabled = false
    } else {
      st.enabled = true
      st.lastRunAt = Double(ctx.clock.nowMs())
      st.audience = audience
      st.verdict = "refuse"
      st.message = why
      st.projects = []
      st.team = HubState.Counts()
      st.skipped = []
      st.warnings = why.map { [$0] } ?? []
    }
    do { try save(st) } catch { log("상태 저장 실패 (\(Self.errorKind(error)))") }
    if holds { log("지식 폴더가 \(outcome == .disabled ? "꺼져서" : "쓸 수 없는 위치라") 답변용 사본 \(removed.count)개를 지움") }
    if outcome == .refused, st0.verdict != "refuse" || st0.message != why { log("지식 폴더 위치를 쓸 수 없어 건너뜀: \(why ?? "")") }
    r.answerRemoved = removed
    return r
  }

  nonisolated static func message(_ c: HubLayout.Check) -> String? {
    switch c {
    case .ok: nil
    case let .warn(m): m
    case let .refuse(m): m
    }
  }

  /// "<label>/docs/…" (or "_team/docs/…"): D's summaries in the owner's folder.
  nonisolated static func inDocs(_ rel: String) -> Bool {
    let p = jsSplit(rel, "/")
    return p.count >= 3 && p[1] == HubLayout.docsDir
  }

  /// What a log line says about a failure: its code ("ENOSPC"…), never its message (that names paths).
  nonisolated static func errorKind(_ e: any Error) -> String {
    if let f = e as? FS.Failure { return f.code }
    return e is HubFolder.Refused ? "refused" : "error"
  }

  /// state/docs as it is now (each valid id with its meta.json size and mtime): a change runs a pass at once, so a
  /// summary D just finished — or the owner deleted — reaches the answer copy without waiting for the interval.
  func docsMark() -> String {
    let dir = DocsInbox.dir(stateDir: ctx.paths.stateDir)
    guard let ids = try? Knowledge.readdir(dir) else { return "" }
    var parts: [String] = []
    for id in ids where DocsInbox.validID(id) {
      if let s = try? FS.stat(JSPath.join(dir, id, DocsInbox.meta)) { parts.append("\(id) \(s.size) \(s.mtimeMs)") }
    }
    return parts.isEmpty ? "" : sha256Hex(parts.joined(separator: "\n"))
  }

  /// What one pass collects.
  struct Pass {
    let secrets: [String]
    /// PRIVATE_TERMS in NFC (review M3: a decomposed term or text must not slip past the filter).
    let terms: [String]
    var skipped: [String: Int] = [:]
    var warnings: [String] = []
    var written: [String] = []
    var removed: [String] = []

    init(secrets: [String], terms: [String]) {
      self.secrets = secrets
      self.terms = terms.map(\.precomposedStringWithCanonicalMapping)
    }

    /// The egress category of a text, nil when it may go into a folder (text and terms compared in NFC).
    func problem(_ text: String) -> String? {
      Egress.problem(text.precomposedStringWithCanonicalMapping, secrets: secrets, privateTerms: terms)
    }
    mutating func skip(_ category: String) { skipped[category, default: 0] += 1 }
    /// A generated line: false (counted) when it must stay out.
    mutating func allowed(_ line: String) -> Bool {
      guard let p = problem(line) else { return true }
      skip(p)
      return false
    }
    mutating func warn(_ w: String) { if !warnings.contains(w) { warnings.append(w) } }
  }

  /// One file the pass wants in a folder.
  struct Want {
    var text: String
    var source: String
  }

  /// What a file is (its manifest `source`).
  enum Kind: String { case sessions, memory, dualBrain = "dual-brain", plans, notes }

  /// One vetted copy of a project's continuity sources: the owner's folder takes it, and the answer copy too unless it
  /// is a memory note that already reaches answers through knowledge/owner-notes/.
  struct Copy {
    /// Relative to the project folder ("memory/x.md", "dual-brain.md", "plans/omc-x.md", "notes/omc-notepad.md").
    let rel: String
    let text: String
    let kind: Kind
    /// Its index line (already filtered); nil when the line failed the filter.
    let line: String?
  }

  /// One file of a project in the owner's folder and what its index shows for it.
  struct Item {
    /// Relative to the owner's folder.
    let rel: String
    let kind: Kind
    let line: String?
    let day: String?
  }

  /// One project folder being built. The owner's counts and index sections are settled only once it is known which
  /// files the pass may write there (`finish`): a path the owner holds is neither counted nor listed as the pass's.
  struct ProjectWork {
    let label: String
    let root: String
    /// The root's real path: every source must resolve under it (or under the Claude memory folder), review M1.
    let realRoot: String
    var copies: [Copy] = []
    /// The project's Claude memory folder is one of knowledge.ownerNotesDirs: its notes reach answers through
    /// knowledge/owner-notes/ already.
    var memoryInOwnerNotes = false
    var items: [Item] = []
    var decisionsFile: String?
    var decisionLines: [(day: String, line: String)] = []
    var docs: [(day: String, line: String)] = []
    var manual: [String] = []
    var days: [String] = []
    var counts = HubState.Counts()
    var sections = HubFiles.ProjectSections()

    mutating func finish(_ wants: [String: Want]) {
      var s = HubFiles.ProjectSections()
      var all = days
      if let f = decisionsFile, wants[f] != nil {
        counts.decisions = decisionLines.count
        s.decisions = KnowledgeHub.newestFirst(decisionLines, day: \.day).map(\.line)
        all += decisionLines.map(\.day)
      }
      for it in items where wants[it.rel] != nil {
        switch it.kind {
        case .sessions:
          counts.sessions += 1
          if let l = it.line { s.sessions.append(l) }
        case .memory:
          counts.memory += 1
          if let l = it.line { s.memory.append(l) }
        case .dualBrain:
          counts.dualBrain = 1
          if let l = it.line { s.continuity.append(l) }
        case .plans:
          counts.plans += 1
          if let l = it.line { s.plans.append(l) }
        case .notes:
          counts.notes += 1
          if let l = it.line { s.continuity.append(l) }
        }
        if let d = it.day { all.append(d) }
      }
      s.docs = KnowledgeHub.newestFirst(docs, day: \.day).map(\.line)
      s.manual = manual
      counts.lastActivity = all.filter { !$0.isEmpty }.max()
      sections = s
    }
  }

  /// A session record of a live project (audience "answer" only), newest first.
  struct SessionItem {
    let label: String
    /// sessions/YYYY-MM/<file>.md (the mirror, relative to the project folder).
    let file: String
    /// owner-sessions/YYYY-MM/<file>.md (relative to knowledge/).
    let kfile: String
    /// The record file under knowledge/.
    let source: String
    let day: String
    let lastDay: String
    let record: SessionRecord?
  }

  /// A summary D finished: state/docs/<id>/meta.json says done and names it.
  struct DocItem {
    let id: String
    /// A live label or _team.
    let label: String
    /// "<label>/docs/<name>.md", relative to the owner's folder (and to the answer copy).
    let rel: String
    let name: String
    let head: HubFiles.DocHead
  }

  /// Everything both trees are built from, read and filtered once per pass.
  struct Plan {
    var projects: [ProjectWork] = []
    var labels: HubFiles.Labels
    /// Chat decisions by live label, and the labels they carry in owner-chat-decisions.md (stale spellings included).
    var chat: [String: [(day: String, text: String)]] = [:]
    var chatLabels: [String: [String]] = [:]
    var sessions: [SessionItem] = []
    var docs: [DocItem] = []
    var slackDecisions: String?
  }

  /// A source file's text (a regular file, never through a link), nil when missing or skipped (counted by category).
  func source(_ path: String, cap: Int, _ pass: inout Pass) -> String? {
    switch HubFolder.read(path, cap: cap) {
    case let .text(t): return t
    case .missing: return nil
    case .notFile: pass.skip("not-file")
    case .tooLarge: pass.skip("too-large")
    case .notText: pass.skip("not-text")
    case .unreadable: pass.skip("unreadable")
    }
    return nil
  }

  /// Review M1: the real path of a source when it and its folder both resolve under `base` (a real path); nil when it
  /// is missing; nil and counted ("outside-project") when either resolves elsewhere (a link out of the project).
  func inside(_ path: String, base: String, _ pass: inout Pass) -> String? {
    guard let dir = SessionMemory.realPath(JSPath.dirname(path)) else { return nil }
    guard Knowledge.isUnder(dir, base) else {
      pass.skip("outside-project")
      return nil
    }
    guard let real = SessionMemory.realPath(path) else { return nil }
    guard Knowledge.isUnder(real, base), real != base else {
      pass.skip("outside-project")
      return nil
    }
    return real
  }

  /// The names in a source folder that resolves under `base` (none, counted once, when it resolves elsewhere).
  func list(_ dir: String, base: String, _ pass: inout Pass) -> [String] {
    guard let real = SessionMemory.realPath(dir) else { return [] }
    guard Knowledge.isUnder(real, base) else {
      pass.skip("outside-project")
      return []
    }
    return (try? Knowledge.readdir(real)) ?? []
  }

  /// A file goes in only when its whole text — and its path: names are visible too — passes the egress filter (else
  /// counted, never written).
  func want(_ rel: String, _ text: String, source: String, _ wants: inout [String: Want], _ pass: inout Pass) -> Bool {
    if let p = pass.problem(rel + "\n" + text) {
      pass.skip(p)
      return false
    }
    wants[rel] = Want(text: text, source: source)
    return true
  }

  // MARK: gathering (both trees)

  func gather(_ pass: inout Pass) -> Plan {
    var live: [HubProjects.Project] = []
    for p in HubFiles.projects(HubProjects.list(ctx.cfg, home: ctx.home)) {
      if HubFiles.usableLabel(p.label) { live.append(p) } else { pass.warn("폴더 이름으로 쓸 수 없는 프로젝트는 건너뛰었어요") }
    }
    let configured = HubProjects.list(ctx.cfg, home: ctx.home) { _ in true }
    var plan = Plan(labels: HubFiles.Labels(live: live, configured: configured))
    let realKnowledge = SessionMemory.realPath(ctx.knowledgeDir) ?? JSPath.resolve([ctx.knowledgeDir], cwd: "/")

    if let real = inside(JSPath.join(ctx.knowledgeDir, "owner-chat-decisions.md"), base: realKnowledge, &pass),
      let text = source(real, cap: Self.maxChatBytes, &pass)
    {
      for l in jsSplit(text, "\n") {
        guard let d = HubFiles.chatDecision(l), let label = plan.labels.live(label: d.label) else { continue }
        plan.chat[label, default: []].append((d.day, d.text))
        if !(plan.chatLabels[label] ?? []).contains(d.label) { plan.chatLabels[label, default: []].append(d.label) }
      }
    }
    plan.sessions = sessionRecords(plan.labels)
    plan.docs = doneDocs(live: Set(live.map(\.label)))
    if let real = inside(JSPath.join(ctx.knowledgeDir, "decisions.md"), base: realKnowledge, &pass) {
      plan.slackDecisions = source(real, cap: Self.maxTeamBytes, &pass)
    }

    let ownerNotes = Set(
      (ctx.cfg.knowledge.ownerNotesDirs ?? []).compactMap { SessionMemory.realPath(JSPath.resolve([expandHome($0, home: ctx.home)], cwd: "/")) })
    let realProjects = SessionMemory.realPath(projectsDir)
    for p in live {
      guard let realRoot = SessionMemory.realPath(p.root) else { continue }
      var w = ProjectWork(label: p.label, root: p.root, realRoot: realRoot)
      gatherCopies(&w, realProjects: realProjects, ownerNotes: ownerNotes, &pass)
      plan.projects.append(w)
    }
    return plan
  }

  /// A project's continuity sources: Claude Code memory (type: project only), .dual-brain, .omc/.omx plans and notes.
  func gatherCopies(_ w: inout ProjectWork, realProjects: String?, ownerNotes: Set<String>, _ pass: inout Pass) {
    let label = w.label
    let base = w.realRoot
    var copies: [Copy] = []
    func copy(_ rel: String, _ text: String, _ kind: Kind, line: String?) {
      if let p = pass.problem("\(label)/\(rel)\n\(text)") {
        pass.skip(p)
        return
      }
      copies.append(Copy(rel: rel, text: text, kind: kind, line: line.flatMap { pass.allowed($0) ? $0 : nil }))
    }
    if hub.collect.memory, let dir = SessionMemory.realPath(JSPath.join(projectsDir, HubFiles.encode(w.root), "memory")) {
      if let rp = realProjects, Knowledge.isUnder(dir, rp), dir != rp {
        w.memoryInOwnerNotes = ownerNotes.contains(dir)
        for name in (try? Knowledge.readdir(dir)) ?? [] where jsEndsWith(name, ".md") && name != "MEMORY.md" && !jsStartsWith(name, ".") {
          guard let real = inside(JSPath.join(dir, name), base: dir, &pass), let note = source(real, cap: Self.maxMemoryBytes, &pass) else { continue }
          let body = HistoryExportText.noteBody(name: ctx.token("name"), nameDa: ctx.token("nameDa"), note: note)
          if let p = pass.problem("\(label)/memory/\(name)\n\(body)") {
            pass.skip(p)
            continue
          }
          guard HistoryExportText.keepNote(note.precomposedStringWithCanonicalMapping, terms: pass.terms) else {
            pass.skip(HistoryExportText.noteType.exec(note)?[1] == "project" ? "secret-pattern" : "not-project")
            continue
          }
          let meta = HubFiles.noteMeta(note)
          let rel = "\(HubLayout.memoryDir)/\(name)"
          copy(rel, body, .memory, line: "- \(meta.name ?? jsSlice(name, 0, -3))" + (meta.description.map { " — \($0)" } ?? "") + " (\(rel))")
        }
      } else {
        pass.skip("outside-project")
      }
    }
    if hub.collect.dualBrain, let real = inside(JSPath.join(w.root, ".dual-brain", "MEMORY.md"), base: base, &pass),
      let text = source(real, cap: Self.maxDualBrainBytes, &pass)
    {
      copy(HubLayout.dualBrain, HubFiles.dualBrainHeader + text, .dualBrain, line: "- \(HubLayout.dualBrain) — .dual-brain/MEMORY.md 사본")
    }
    if hub.collect.plans {
      for kind in ["omc", "omx"] {
        let dir = JSPath.join(w.root, ".\(kind)", "plans")
        for name in list(dir, base: base, &pass) where jsEndsWith(name, ".md") && !jsStartsWith(name, ".") {
          guard let real = inside(JSPath.join(dir, name), base: base, &pass), let text = source(real, cap: Self.maxPlanBytes, &pass) else { continue }
          let rel = "\(HubLayout.plansDir)/\(kind)-\(name)"
          copy(rel, HubFiles.planHeader(source: ".\(kind)/plans/\(name)") + text, .plans, line: "- \(rel)" + (HubFiles.heading(text).map { " — \($0)" } ?? ""))
        }
      }
    }
    if hub.collect.notes {
      for (src, name) in [(".omc/notepad.md", "omc-notepad.md"), (".omc/project-memory.json", "omc-project-memory.json"), (".omx/notepad.md", "omx-notepad.md")] {
        guard let real = inside(JSPath.join(w.root, src), base: base, &pass), let text = source(real, cap: Self.maxNotesBytes, &pass) else { continue }
        let rel = "\(HubLayout.notesDir)/\(name)"
        copy(rel, text, .notes, line: "- \(rel) — \(src) 사본")
      }
    }
    w.copies = copies
  }

  private static let sessionFile = JSRegex(#"^owner-sessions/(\d{4}-\d{2})/([^/]+\.md)$"#)

  /// The session records of live projects (non-archived, under owner-sessions/), matched by their cwd — none unless
  /// the audience is "answer". Read from session memory's cursor (state/session-memory.json), newest first.
  func sessionRecords(_ labels: HubFiles.Labels) -> [SessionItem] {
    guard ctx.cfg.sessionMemory.audience == .answer else { return [] }
    let file = JSPath.join(ctx.paths.stateDir, "session-memory.json")
    guard let bytes = try? FS.readFile(file), let v = try? JSONParser.parse(utf8: bytes), case .object = v else { return [] }
    let st = SessionMemoryState(json: v)
    var out: [(at: Double, item: SessionItem)] = []
    for (_, s) in st.sessions where !s.archived {
      guard let f = s.file, let m = Self.sessionFile.exec(f), let month = m[1], let name = m[2],
        let label = s.cwd.isEmpty ? labels.live(label: s.project) : labels.live(cwd: s.cwd)
      else { continue }
      let at = s.startedAt ?? s.lastAt ?? 0
      out.append(
        (
          at,
          SessionItem(
            label: label, file: "\(HubLayout.sessionsDir)/\(month)/\(name)", kfile: f, source: JSPath.join(ctx.knowledgeDir, f),
            day: SessionRecordText.day(at, ctx.timeZone), lastDay: SessionRecordText.day(s.lastAt ?? at, ctx.timeZone), record: s.record)
        ))
    }
    return out.enumerated().sorted { a, b in
      if a.element.at != b.element.at { return a.element.at > b.element.at }
      return a.offset < b.offset
    }.map(\.element.item)
  }

  /// The summaries D finished, from state/docs/<id>/meta.json only: a valid id, status done, `summaryFile` shaped
  /// "<project>/docs/<name>.md" with <project> its own and a live label or _team.
  func doneDocs(live: Set<String>) -> [DocItem] {
    let dir = DocsInbox.dir(stateDir: ctx.paths.stateDir)
    var out: [DocItem] = []
    for id in (try? Knowledge.readdir(dir)) ?? [] where DocsInbox.validID(id) {
      guard case let .text(t) = HubFolder.read(JSPath.join(dir, id, DocsInbox.meta), cap: Self.maxMetaBytes), let v = try? JSONParser.parse(t)
      else { continue }
      let m = DocMeta(json: v)
      guard m.id == id, m.status == .done, let f = m.summaryFile, let p = HubFolder.parts(f), p.count == 3, p[1] == HubLayout.docsDir,
        jsEndsWith(p[2], ".md"), p[0] == m.project, live.contains(p[0]) || p[0] == HubLayout.teamLabel
      else { continue }
      out.append(DocItem(id: id, label: p[0], rel: f, name: p[2], head: HubFiles.DocHead(title: m.title, kind: m.kind.label, date: m.date, id: id)))
    }
    return out
  }

  // MARK: the owner's folder

  /// Writes the owner's folder: the copies, decisions, the session mirror, the indexes; files the owner put there are
  /// listed by name (never read); D's summaries are indexed from their meta. Returns the project folders built.
  func syncOwner(root: String, _ plan: Plan, _ st: inout HubState, _ pass: inout Pass) -> [ProjectWork] {
    var works = plan.projects
    var wants: [String: Want] = [:]
    let realKnowledge = SessionMemory.realPath(ctx.knowledgeDir) ?? JSPath.resolve([ctx.knowledgeDir], cwd: "/")
    for i in works.indices {
      let label = works[i].label
      var sessionDecisions: [(day: String, text: String, file: String?)] = []
      for s in plan.sessions where s.label == label {
        var mirrored: String?
        if let real = inside(s.source, base: realKnowledge, &pass), let text = source(real, cap: Self.maxSessionBytes, &pass) {
          let r = s.record
          let title = r.map { jsTrim($0.title).isEmpty ? SessionRecordText.fallbackTitle(label) : $0.title } ?? SessionRecordText.fallbackTitle(label)
          let line = "- \(s.day) · \(Knowledge.collapse(title)) — 결정 \(r?.decisions.count ?? 0) · 결과 \(r?.results.count ?? 0) (\(s.file))"
          let rel = "\(label)/\(s.file)"
          if want(rel, text, source: Kind.sessions.rawValue, &wants, &pass) {
            works[i].items.append(Item(rel: rel, kind: .sessions, line: pass.allowed(line) ? line : nil, day: s.lastDay))
            mirrored = s.file
          }
        }
        for d in s.record?.decisions ?? [] { sessionDecisions.append((s.day, jsSlice(SessionRecordText.decisionLine(d), 2), mirrored)) }
      }
      let chatLines = Self.newestFirst(plan.chat[label] ?? [], day: \.day).map { HubFiles.decisionLine(day: $0.day, text: $0.text) }.filter {
        pass.allowed($0)
      }
      let sessionLines = sessionDecisions.map { HubFiles.decisionLine(day: $0.day, text: $0.text, session: $0.file) }.filter { pass.allowed($0) }
      if !chatLines.isEmpty || !sessionLines.isEmpty {
        let rel = "\(label)/\(HubLayout.decisions)"
        if want(rel, HubFiles.decisionsFile(label: label, chat: chatLines, sessions: sessionLines), source: "decisions", &wants, &pass) {
          works[i].decisionsFile = rel
          works[i].decisionLines = (chatLines + sessionLines).map { (jsSlice($0, 3, 13), $0) }
        }
      }
      for c in works[i].copies {
        let rel = "\(label)/\(c.rel)"
        wants[rel] = Want(text: c.text, source: c.kind.rawValue)
        works[i].items.append(Item(rel: rel, kind: c.kind, line: c.line, day: nil))
      }
    }
    var team = HubState.Counts()
    let teamDecisions = "\(HubLayout.teamLabel)/slack-decisions.md"
    if let text = plan.slackDecisions, want(teamDecisions, text, source: "slack-decisions", &wants, &pass) { team.slackDecisions = 1 }

    // What else is in the folder: ours from earlier passes (still ours only while unchanged), D's, the owner's.
    var mine: [String: HubState.Entry] = [:]
    for (rel, e) in st.manifest(root) {
      if Self.unchanged(root: root, rel: rel, e) { mine[rel] = e } else { pass.warn("직접 고친 파일은 그대로 두고 더 이상 갱신하지 않아요: \(rel)") }
    }
    let indexes = [HubLayout.index] + works.map { "\($0.label)/\(HubLayout.index)" }
    let docRels = Set(plan.docs.map(\.rel))
    var blocked = Set<String>()
    var rootManual: [String] = []
    let (files, cut) = HubFolder.walk(root: root)
    if cut { pass.warn("폴더에 파일이 너무 많아 일부만 살펴봤어요") }
    for rel in files where mine[rel] == nil {
      if wants[rel] != nil || indexes.contains(rel) {
        blocked.insert(rel)
        wants[rel] = nil
        pass.warn("같은 이름의 파일이 있어 건너뛰었어요: \(rel)")
      }
      if docRels.contains(rel) { continue }  // D's summary: indexed from its meta below
      // The owner's own file: listed by name, never read.
      let parts = jsSplit(rel, "/")
      if parts.count > 1, let i = works.firstIndex(where: { $0.label == parts[0] }) {
        let line = "- " + parts.dropFirst().joined(separator: "/")
        if pass.allowed(line) {
          works[i].counts.manual += 1
          works[i].manual.append(line)
        }
      } else {
        if parts.count > 1 && parts[0] == HubLayout.teamLabel { team.manual += 1 }
        rootManual.append("- \(rel)")
      }
    }
    for rel in Array(wants.keys) + indexes where mine[rel] == nil && !blocked.contains(rel) && HubFolder.lstat(JSPath.join(root, rel)) != nil {
      blocked.insert(rel)
      wants[rel] = nil
      pass.warn("같은 이름의 파일이 있어 건너뛰었어요: \(rel)")
    }
    if blocked.contains(teamDecisions) { team.slackDecisions = 0 }
    let present = Set(files)
    var teamLines: [(day: String, line: String)] = []
    for d in plan.docs where present.contains(d.rel) {
      if d.label == HubLayout.teamLabel {
        team.docs += 1
        teamLines.append((d.head.date ?? "", HubFiles.docLine(d.head, path: d.rel)))
      } else if let i = works.firstIndex(where: { $0.label == d.label }) {
        works[i].counts.docs += 1
        let line = HubFiles.docLine(d.head, path: "\(HubLayout.docsDir)/\(d.name)")
        if pass.allowed(line) { works[i].docs.append((d.head.date ?? "", line)) }
        if let day = d.head.date { works[i].days.append(day) }
      }
    }

    for i in works.indices {
      works[i].finish(wants)
      let rel = "\(works[i].label)/\(HubLayout.index)"
      if !blocked.contains(rel) { _ = want(rel, HubFiles.projectIndex(label: works[i].label, works[i].sections), source: "index", &wants, &pass) }
    }
    var teamIndex: [String] = []
    if team.slackDecisions > 0 { teamIndex.append("- \(teamDecisions) — Slack 채널에서 정리한 결정 기록 사본") }
    teamIndex += Self.newestFirst(teamLines, day: \.day).map(\.line)
    let projectLines = works.map { HubFiles.projectLine(label: $0.label, $0.counts) }.filter { pass.allowed($0) }
    if !blocked.contains(HubLayout.index) {
      let text = HubFiles.rootIndex(projects: projectLines, team: teamIndex.filter { pass.allowed($0) }, manual: rootManual.filter { pass.allowed($0) })
      _ = want(HubLayout.index, text, source: "index", &wants, &pass)
    }
    st.team = team
    syncOwnerFiles(root: root, wants: wants, mine: mine, &st, &pass)
    return works
  }

  /// Newest first by day (YYYY-MM-DD), later entries first within a day.
  nonisolated static func newestFirst<T>(_ items: [T], day: (T) -> String) -> [T] {
    items.enumerated().sorted { a, b in
      let x = day(a.element)
      let y = day(b.element)
      if x != y { return x > y }
      return a.offset > b.offset
    }.map(\.element)
  }

  /// Still exactly what the pass wrote (or gone): the file is the pass's to rewrite or remove. A link, a folder or other
  /// content there is the owner's now.
  nonisolated static func unchanged(root: String, rel: String, _ e: HubState.Entry) -> Bool {
    guard HubFolder.parts(rel) != nil else { return false }
    let path = JSPath.join(root, rel)
    guard let st = HubFolder.lstat(path) else { return true }
    guard HubFolder.isFile(st), let bytes = try? FS.readFile(path) else { return false }
    let sha = sha256Hex(bytes: bytes)
    return sha == e.sha || (e.prev.map { $0 == sha } ?? false)
  }

  /// The owner's folder: writes what is wanted, removes what the pass wrote before and wants no more. Claims are saved
  /// before anything is written (a pass killed half-way leaves nothing that later looks like the owner's). Nothing under
  /// a docs/ folder is ever written or removed (D's summaries are D's alone).
  func syncOwnerFiles(root: String, wants input: [String: Want], mine all: [String: HubState.Entry], _ st: inout HubState, _ pass: inout Pass) {
    var wants = input.filter { !Self.inDocs($0.key) }
    let mine = all.filter { !Self.inDocs($0.key) }
    for rel in wants.keys.sorted() where mine[rel] == nil && HubFolder.lstat(JSPath.join(root, rel)) != nil {
      wants[rel] = nil
      pass.warn("같은 이름의 파일이 있어 건너뛰었어요: \(rel)")
    }
    var claim = mine
    for (rel, w) in wants {
      let sha = sha256Hex(w.text)
      claim[rel] = HubState.Entry(sha: sha, source: w.source, prev: mine[rel].flatMap { $0.sha == sha ? nil : $0.sha })
    }
    st.setManifest(root, claim)
    do { try save(st) } catch {
      pass.warn("상태를 저장하지 못해 이번 회차에는 폴더를 고치지 않았어요")
      st.setManifest(root, mine)
      return
    }
    var final: [String: HubState.Entry] = [:]
    for rel in wants.keys.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
      let w = wants[rel]!
      do {
        if try HubFolder.write(root: root, rel: rel, text: w.text) { pass.written.append(rel) }
        final[rel] = HubState.Entry(sha: sha256Hex(w.text), source: w.source)
      } catch {
        if let e = mine[rel] { final[rel] = e }  // unchanged: the old file (atomic write) or none
        pass.warn("파일을 쓰지 못했어요: \(rel)")
      }
    }
    var removed: [String] = []
    for rel in mine.keys.sorted() where wants[rel] == nil {
      do {
        try HubFolder.remove(root: root, rel: rel)
        removed.append(rel)
      } catch {
        final[rel] = mine[rel]
        pass.warn("파일을 지우지 못했어요: \(rel)")
      }
    }
    HubFolder.pruneEmpty(root: root, removed: removed)
    pass.removed = removed
    st.setManifest(root, final)
  }

  // MARK: the answer copy (knowledge/hub/)

  /// Writes the bot-owned answer copy: the vetted copies, D's done summaries (read from the owner's folder and checked
  /// again — the head's 자료 id must be the meta's, the whole text must pass the filter), and INDEX files that link to
  /// what knowledge/ already holds. Exact: everything else under it is removed.
  func syncAnswer(ownerRoot: String?, _ plan: Plan, _ st: inout HubState, _ pass: inout Pass) -> (written: [String], removed: [String]) {
    let aroot = answerRoot
    var wants: [String: Want] = [:]
    var docLines: [String: [(day: String, line: String)]] = [:]
    var docCounts: [String: Int] = [:]
    if let ownerRoot, let realOwner = SessionMemory.realPath(ownerRoot) {
      for d in plan.docs {
        guard let real = inside(JSPath.join(ownerRoot, d.rel), base: realOwner, &pass), let text = source(real, cap: Self.maxSummaryBytes, &pass) else { continue }
        guard let head = HubFiles.docHead(text), head.id == d.id else {
          pass.skip("not-summary")
          continue
        }
        guard want(d.rel, text, source: "docs", &wants, &pass) else { continue }
        docCounts[d.label, default: 0] += 1
        let line = HubFiles.docLine(d.head, path: d.label == HubLayout.teamLabel ? d.rel : "\(HubLayout.docsDir)/\(d.name)")
        if pass.allowed(line) { docLines[d.label, default: []].append((d.head.date ?? "", line)) }
      }
    }
    let k = ctx.knowledgeDir
    let chatFile = JSPath.join(k, "owner-chat-decisions.md")
    var counts: [(key: String, value: HubState.AnswerCounts)] = []
    for w in plan.projects {
      let label = w.label
      var s = HubFiles.AnswerSections()
      var c = HubState.AnswerCounts()
      if let n = plan.chat[label]?.count, n > 0, FS.exists(chatFile) {
        let names = (plan.chatLabels[label] ?? [label]).map { "`\($0)`" }.joined(separator: ", ")
        let line = "- ../../owner-chat-decisions.md — 줄 머리의 프로젝트가 \(names)인 줄 \(n)개"
        if pass.allowed(line) { s.decisions.append(line) }
      }
      for item in plan.sessions where item.label == label && FS.exists(item.source) {
        let line = "- ../../\(item.kfile) (\(item.day))"
        if pass.allowed(line) { s.sessions.append(line) }
      }
      for copy in w.copies where !(copy.kind == .memory && w.memoryInOwnerNotes) {
        wants["\(label)/\(copy.rel)"] = Want(text: copy.text, source: copy.kind.rawValue)
        switch copy.kind {
        case .memory:
          c.memory += 1
          if let l = copy.line { s.memory.append(l) }
        case .dualBrain:
          c.dualBrain = 1
          if let l = copy.line { s.continuity.append(l) }
        case .plans:
          c.plans += 1
          if let l = copy.line { s.plans.append(l) }
        case .notes:
          c.notes += 1
          if let l = copy.line { s.continuity.append(l) }
        case .sessions: break
        }
      }
      if w.memoryInOwnerNotes && hub.collect.memory && FS.exists(JSPath.join(k, "owner-notes")) {
        s.memory.append("- ../../owner-notes/ — 이 프로젝트의 Claude 메모는 여기 있어요")
      }
      c.docs = docCounts[label] ?? 0
      s.docs = Self.newestFirst(docLines[label] ?? [], day: \.day).map(\.line)
      _ = want("\(label)/\(HubLayout.index)", HubFiles.answerProjectIndex(label: label, s), source: "index", &wants, &pass)
      counts.append((label, c))
    }
    var links: [String] = []
    if FS.exists(JSPath.join(k, "decisions.md")) { links.append("- ../decisions.md — Slack 채널에서 정리한 결정 기록") }
    if FS.exists(JSPath.join(k, WorkStatusText.file)) {
      links.append("- ../\(WorkStatusText.file) — 진행 현황: 등록한 사람이 무엇을 했고 무엇이 진행 중인지 (PR·Slack에서 자동 정리)")
    }
    if FS.exists(JSPath.join(k, WorkStatusText.teamDir)) {
      links.append("- ../\(WorkStatusText.teamDir)/ — 등록한 사람마다 달별 기록 (<이름>/<YYYY-MM>.md, 진행 현황이 쌓음)")
    }
    if FS.exists(chatFile) { links.append("- ../owner-chat-decisions.md — Claude Code 대화에서 정한 결정 (줄마다 프로젝트 이름)") }
    if ctx.cfg.sessionMemory.audience == .answer && FS.exists(JSPath.join(k, "owner-sessions.md")) {
      links.append("- ../owner-sessions.md — 작업 세션 기록 목록 (최신순)")
    }
    let team = Self.newestFirst(docLines[HubLayout.teamLabel] ?? [], day: \.day).map(\.line)
    let projectLines = counts.map { HubFiles.answerProjectLine(label: $0.key, $0.value) }.filter { pass.allowed($0) }
    _ = want(HubLayout.index, HubFiles.answerRootIndex(projects: projectLines, team: team, links: links.filter { pass.allowed($0) }), source: "index", &wants, &pass)

    var written: [String] = []
    var final: [String: HubState.Entry] = [:]
    var removedRoot: [String] = []
    // A link or a file where the answer copy's folder belongs is removed (never followed); then the folder is made.
    if let s = HubFolder.lstat(aroot), !HubFolder.isDir(s), unlink(aroot) == 0 { removedRoot = [HubLayout.answerDirName] }
    do {
      try FS.mkdirp(k)
      _ = try HubFolder.ensureDir(root: k, [HubLayout.answerDirName])
      for rel in wants.keys.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
        let w = wants[rel]!
        do {
          if try HubFolder.write(root: aroot, rel: rel, text: w.text) { written.append(rel) }
          final[rel] = HubState.Entry(sha: sha256Hex(w.text), source: w.source)
        } catch {
          pass.warn("답변용 사본 파일을 쓰지 못했어요: \(rel)")
        }
      }
    } catch {
      pass.warn("답변용 사본 폴더를 만들지 못했어요")
      log("답변용 사본 폴더를 만들지 못함 (\(Self.errorKind(error)))")
    }
    // Exact: what the pass did not write this time goes (earlier copies, a summary that now fails, stray files).
    let removed = removedRoot + HubFolder.sweep(root: aroot, keep: Set(final.keys))
    st.setAnswerFiles(final)
    st.answerDir = aroot
    st.answerProjects = counts
    st.answerTeamDocs = docCounts[HubLayout.teamLabel] ?? 0
    return (written, removed)
  }

  // MARK: CLI

  /// `hub status`: the settings, the location verdict and the last pass — counts, categories and paths, no content.
  public func status() -> String {
    let st = load()
    func when(_ ms: Double) -> String { ms > 0 ? (jsISOString(ms) ?? "-") : "-" }
    let v = locationVerdict()
    let verdict: String =
      switch v {
      case .ok: "ok"
      case let .warn(m): "warn (\(m))"
      case let .refuse(m): "refuse (\(m))"
      }
    let collect = [
      hub.collect.memory ? "memory" : nil, hub.collect.dualBrain ? "dualBrain" : nil, hub.collect.plans ? "plans" : nil,
      hub.collect.notes ? "notes" : nil, hub.collect.recaps ? "recaps" : nil,
    ].compactMap { $0 }.joined(separator: ",")
    var lines = [
      "enabled=\(hub.enabled) · dir=\(HubLayout.root(hub, home: ctx.home) ?? hub.dir) · 위치=\(verdict) · collect=\(collect)",
      "lastRunAt=\(when(st.lastRunAt)) · projects=\(st.projects.count) · files=\(st.dir.map { st.manifest($0).count } ?? 0)",
    ]
    for (label, c) in st.projects {
      lines.append(
        "- \(label): 결정 \(c.decisions) · 작업 기록 \(c.sessions) · 자료 \(c.docs) · 메모 \(c.memory) · dual-brain \(c.dualBrain) · 계획 \(c.plans) · 노트 \(c.notes) · 직접 넣은 자료 \(c.manual)"
          + (c.lastActivity.map { " · 최근 활동 \($0)" } ?? ""))
    }
    if st.lastRunAt > 0 && st.verdict != "refuse" {
      lines.append("\(HubLayout.teamLabel): slack-decisions \(st.team.slackDecisions) · 자료 \(st.team.docs) · 직접 넣은 자료 \(st.team.manual)")
    }
    let a = st.answerProjects.reduce(into: HubState.AnswerCounts()) { t, c in
      t.docs += c.value.docs
      t.memory += c.value.memory
      t.plans += c.value.plans
      t.notes += c.value.notes + c.value.dualBrain
    }
    lines.append(
      "answer=\(answerRoot) · files=\(st.answerManifest.count) · 자료 \(a.docs + st.answerTeamDocs) · 메모 \(a.memory) · 계획 \(a.plans) · 이어가기 \(a.notes)")
    if !st.skipped.isEmpty { lines.append("skipped=" + st.skipped.map { "\($0.key) \($0.value)" }.joined(separator: ", ")) }
    for w in st.warnings { lines.append("warning=\(w)") }
    if !st.previousDirs.isEmpty { lines.append("previous=\(st.previousDirs.joined(separator: ", ")) (그대로 두었어요)") }
    return lines.joined(separator: "\n")
  }
}
