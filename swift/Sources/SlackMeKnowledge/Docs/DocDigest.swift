// Agent D (private/knowledge-hub/PLAN.md §3.2): imported documents (state/docs/<id>/, written by the save tool's
// doc-import) summarised into the knowledge folder as <root>/<project>/docs/<date>-<slug>.md. One background pass, never
// overlapping (an in-process flag and state/docs-digest.lock, also against `slackme-bot docs run`), only while
// hub.enabled and the folder's location passes HubLayout.check. A pass takes up to hub.maxDocsPerRun documents, oldest
// first: pending ones, and failed ones with tries left once hub.intervalMin has passed since the failure.
//   - a private term in the title or text → rejected before any model run; a secret → failed for good
//   - tool-less text runs on hub.docsModel with DocSummary.jsonSchema: the whole text, or parts of it (chunkChars each,
//     at most maxChunks) and a merge run. Any run saying work=false → rejected, "업무 자료로 보이지 않아요", nothing
//     written to the folder.
//   - the summary file (DocDigestText.file), checked whole by the egress filter (refused → failed), written beside its
//     name and renamed; then meta.json (done, summaryFile, updatedAt). A document deleted meanwhile gets no summary:
//     the meta write finds its folder gone and takes back the summary it just wrote.
// A failed run (an error, no verdict, no summary, a refused or unwritable summary) is retried at a later pass, at most
// maxAttempts runs in all; a model that cannot start at all stops the pass without counting and the passes rest for
// hub.intervalMin. meta.json gets two keys DocMeta keeps as unknown ones: "attempts" (model runs so far) and, once done,
// "summaryRoot" (the folder root the summary went under, so doc-delete finds it after hub.dir moved). Never throws. Log
// lines carry kinds and counts only (never titles, text or the model's words).
// Link imports (agent L, PLAN §9, §10): a document with `sourceURL` and no text.md is fetched first (LinkFetch: one
// connector run, Notion or Confluence). A private term in its title or link rejects it before any run. A failed fetch
// is a try like a failed summary (same cap, same hub.intervalMin wait); a fetched page is not (its summary is the next
// try); a `claude` that cannot start pauses the passes like the model. A page with a private term is rejected, one with a
// secret fails for good, before it is kept. Else it goes to text.md (0600, written beside it and renamed, the folder
// never created), meta.json gets its title (when the title was the host), chars, "truncated"
// (only part of the page came back) and back to pending, and it is filed at once like any import. The summary names the
// link ("- 원본 링크: …", third line) only when the link passes the egress check on its own. Every egress check here runs
// on NFC text with NFC terms (PLAN §10 M3).
import Darwin
import Foundation
import SlackMeKit
import SlackMeLLM

/// What one pass did (for the CLI and the tests).
public struct DocPassResult: Sendable, Equatable {
  public enum Outcome: String, Sendable { case disabled, idle, location, busy, ran }
  public var outcome: Outcome
  /// Documents taken this pass.
  public var taken = 0
  public var done = 0
  public var rejected = 0
  public var failed = 0
  /// Model runs made (link fetches included).
  public var runs = 0
  /// Link documents whose page was fetched.
  public var fetched = 0
  /// Problem kinds met (DocDigest.Problem).
  public var problems: [String] = []
  /// Why the folder cannot be used (outcome .location).
  public var location: String?
  public init(_ outcome: Outcome) { self.outcome = outcome }
}

@BotActor
public final class DocDigest {
  /// Problem kinds (log lines and DocPassResult.problems).
  public enum Problem {
    /// The run failed, or gave no verdict or no summary.
    public static let distillFailed = "distill-failed"
    /// The summary failed the egress filter.
    public static let egressRefused = "egress-refused"
    /// A summary or meta.json could not be written.
    public static let writeFailed = "write-failed"
    /// A document's text could not be read.
    public static let readFailed = "read-failed"
    /// The model could not start at all (nothing counted against the document).
    public static let modelUnavailable = "model-unavailable"
    /// A link's page did not come back (LinkFetch's reason is in meta.json).
    public static let fetchFailed = "fetch-failed"
    /// The connector run's `claude` could not start at all (nothing counted against the document).
    public static let connectorUnavailable = "connector-unavailable"
  }

  public let ctx: KnowledgeContext
  let text: any TextEngine
  /// Link imports' pages (agent L).
  let links: LinkFetch
  let log: @Sendable (String) -> Void
  /// The verdict on the folder's location (HubLayout.check with this Mac's paths; tests inject one).
  let location: @Sendable (KnowledgeContext) -> HubLayout.Check
  private var running = false
  /// The last refusal logged (a blocked pass is logged once, not every tick).
  private var lastBlocked: String?
  /// Documents whose new status could not be written, left alone until then (ms): no model run every tick for them.
  private var holdUntil: [String: Int] = [:]
  /// The model could not start: passes wait until then (ms), unless forced.
  private var pauseUntil = 0

  /// Model runs per document before it stays failed.
  public nonisolated static let maxAttempts = 3
  /// Parts of a long document: UTF-16 units each, and at most this many (the rest is not read).
  public nonisolated static let chunkChars = 60_000
  public nonisolated static let maxChunks = 8
  public nonisolated static let rejectedReason = "업무 자료로 보이지 않아요"
  nonisolated static let noProjectReason = "작업 프로젝트 목록에 없는 프로젝트예요 · 프로젝트를 다시 넣거나 자료를 지워 주세요"

  public convenience init(ctx: KnowledgeContext, text: any TextEngine) {
    self.init(ctx: ctx, text: text, log: { Log.write("docs", $0) }, location: DocDigest.check)
  }

  /// `links`: the link fetch (default: LinkFetch over this context, the configured `claude`).
  public init(
    ctx: KnowledgeContext, text: any TextEngine, log: @escaping @Sendable (String) -> Void,
    location: @escaping @Sendable (KnowledgeContext) -> HubLayout.Check, links: LinkFetch? = nil
  ) {
    self.ctx = ctx
    self.text = text
    self.log = log
    self.location = location
    self.links = links ?? LinkFetch(ctx: ctx)
  }

  /// HubLayout.check for this context's config, home and data root (the work projects from the config).
  public nonisolated static func check(_ ctx: KnowledgeContext) -> HubLayout.Check {
    HubLayout.check(ctx.cfg.hub, home: ctx.home, dataRoot: ctx.paths.dataRoot, projectRoots: ctx.cfg.knowledge.chatDecisions?.projects ?? [])
  }

  struct Doc {
    var meta: DocMeta
    /// Model runs made for it so far (meta.json "attempts", a key DocMeta keeps as is).
    var attempts: Int
  }

  /// Every document in state/docs/, oldest first (ids sort by import time); folders without a readable meta.json skipped.
  func load() -> [Doc] {
    guard let names = try? Knowledge.readdir(DocsInbox.dir(stateDir: ctx.paths.stateDir)) else { return [] }
    return names.filter(DocsInbox.validID).compactMap(reload)
  }

  /// One document as its meta.json says now; nil when it is gone or unreadable.
  func reload(_ id: String) -> Doc? {
    let file = JSPath.join(DocsInbox.docDir(stateDir: ctx.paths.stateDir, id: id), DocsInbox.meta)
    guard let t = try? FS.readText(file), let v = try? JSONParser.parse(t), case .object = v else { return nil }
    var m = DocMeta(json: v)
    m.id = id
    let n = v["attempts"]?.numberValue ?? 0
    return Doc(meta: m, attempts: n.isFinite && n >= 0 && n < 1_000 ? Int(n) : Self.maxAttempts)
  }

  /// The documents as the app and the CLI list them (no text).
  public func documents() -> [DocMeta] { load().map(\.meta) }

  func due(_ d: Doc, now: Int, force: Bool) -> Bool {
    if let until = holdUntil[d.meta.id], now < until { return false }
    switch d.meta.status {
    case .pending: return true
    case .failed:
      return d.attempts < Self.maxAttempts && (force || Double(now) - (d.meta.updatedAt ?? 0) >= Double(ctx.cfg.hub.intervalMin) * 60_000)
    case .done, .rejected: return false
    }
  }

  // MARK: the pass

  /// KnowledgeService.maybeDigestDocs: one pass when something is due; returns at once while a pass runs; never throws.
  public func maybeRun(secrets: [String]) async { _ = await run(secrets: secrets, force: false) }

  /// One pass (`force`: failed documents with tries left are retried now — the CLI's `run`).
  public func run(secrets: [String], force: Bool) async -> DocPassResult {
    guard ctx.cfg.hub.enabled else { return DocPassResult(.disabled) }
    if running { return DocPassResult(.busy) }
    let now = ctx.clock.nowMs()
    if force {
      holdUntil = [:]
      pauseUntil = 0
    }
    if now < pauseUntil { return DocPassResult(.idle) }
    let waiting = load().filter { due($0, now: now, force: force) }.count
    if waiting == 0 { return DocPassResult(.idle) }
    let verdict = location(ctx)
    guard verdict.usable, let root = HubLayout.root(ctx.cfg.hub, home: ctx.home) else {
      var why = "폴더 위치는 ~/ 또는 / 로 시작하는 경로여야 해요"
      if case let .refuse(m) = verdict { why = m }
      if lastBlocked != why { log("자료 요약 보류 (대기 \(waiting)개): \(why)") }
      lastBlocked = why
      var r = DocPassResult(.location)
      r.location = why
      return r
    }
    lastBlocked = nil
    running = true
    defer { running = false }
    guard let lock = PassLock(JSPath.join(ctx.paths.stateDir, "docs-digest.lock")) else { return DocPassResult(.busy) }
    defer { lock.release() }

    var r = DocPassResult(.ran)
    let labels = HubProjects.list(ctx.cfg, home: ctx.home).map(\.label) + [HubLayout.teamLabel]
    // Read again under the lock: a pass in another process may have just settled some.
    for d in load() where due(d, now: now, force: force) {
      guard labels.contains(where: { jsStrictEquals($0, d.meta.project) }) else {
        // Its project left the list (or its folder is gone): say so, without using up a try; it goes on once it is back.
        if d.meta.status != .failed || d.meta.reason != Self.noProjectReason { settle(d, .failed, reason: Self.noProjectReason, attempts: nil, &r) }
        continue
      }
      if r.taken >= ctx.cfg.hub.maxDocsPerRun { break }
      r.taken += 1
      if await process(d, root: root, secrets: secrets, &r) { break }
    }
    if r.taken > 0 || !r.problems.isEmpty {
      var kinds: [String: Int] = [:]
      for p in r.problems { kinds[p, default: 0] += 1 }
      log(
        "자료 요약 \(r.taken)개: 완료 \(r.done) · 업무 자료 아님 \(r.rejected) · 실패 \(r.failed) (모델 실행 \(r.runs)회)"
          + (r.fetched == 0 ? "" : " · 링크 \(r.fetched)개 가져옴")
          + (kinds.isEmpty ? "" : " · 문제 " + kinds.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")))
    }
    return r
  }

  enum Verdict {
    case notWork, noSummary
    case summary(DocSummary)
  }

  /// The egress check on NFC text with NFC private terms (PLAN §10 M3; Egress itself stays as TS has it).
  func problem(_ s: String, secrets: [String]) -> String? {
    Egress.problem(s.precomposedStringWithCanonicalMapping, secrets: secrets, privateTerms: ctx.privateTerms().map { $0.precomposedStringWithCanonicalMapping })
  }

  /// One document. True = stop the pass (the model, or a link's connector run, cannot start at all).
  func process(_ doc: Doc, root: String, secrets: [String], _ r: inout DocPassResult) async -> Bool {
    var d = doc
    let dir = DocsInbox.docDir(stateDir: ctx.paths.stateDir, id: d.meta.id)
    // A link import: its page first (then it is filed below like any other document).
    if let url = d.meta.sourceURL, !FS.exists(JSPath.join(dir, DocsInbox.text)) {
      switch await fetch(d, url: url, secrets: secrets, &r) {
      case .stop: return true
      case .settled: return false
      case let .fetched(next): d = next
      }
    }
    let body: String
    do {
      guard DocSummaryFile.validDate(d.meta.date) else { throw BotError("date") }
      body = try FS.readText(JSPath.join(dir, DocsInbox.text))
    } catch {
      r.problems.append(Problem.readFailed)
      r.failed += 1
      settle(d, .failed, reason: "자료 파일을 읽지 못했어요 · 지우고 다시 넣어 주세요", attempts: Self.maxAttempts, &r)
      return false
    }
    // Before anything reaches the model (one egress check per text): a private term anywhere is not work material; a
    // secret never leaves.
    let found = [d.meta.title, body].compactMap { problem($0, secrets: secrets) }
    if found.contains("private-term") {
      r.rejected += 1
      settle(d, .rejected, reason: Self.rejectedReason, attempts: nil, &r)
      return false
    }
    if let p = found.first {
      r.failed += 1
      settle(d, .failed, reason: "자료에 비밀값으로 보이는 문자열이 있어요 (\(p)) · 빼고 다시 넣어 주세요", attempts: Self.maxAttempts, &r)
      return false
    }
    let attempt = d.attempts + 1
    let verdict: Verdict
    do {
      verdict = try await summarise(d.meta, body, &r)
    } catch {
      if SessionMemory.isGlobal(error) {
        // No claude to start, or the role is refused: nothing about this document. Stop; it waits as it was, and the
        // passes rest for hub.intervalMin (not a failed start every tick).
        r.problems.append(Problem.modelUnavailable)
        r.taken -= 1
        pauseUntil = ctx.clock.nowMs() + retryMs
        return true
      }
      verdict = .noSummary
    }
    switch verdict {
    case .notWork:
      r.rejected += 1
      settle(d, .rejected, reason: Self.rejectedReason, attempts: attempt, &r)
    case .noSummary:
      r.problems.append(Problem.distillFailed)
      r.failed += 1
      fail(d, attempt, "요약하지 못했어요", &r)
    case let .summary(s):
      // A link import names its link, when the link alone passes the rules and the egress check.
      let link = d.meta.sourceURL.flatMap { u -> String? in
        guard case .ok = DocLink.check(u), problem(u, secrets: secrets) == nil else { return nil }
        return u
      }
      let file = DocDigestText.file(s, d.meta, link: link)
      if let p = problem(file, secrets: secrets) {
        r.problems.append(Problem.egressRefused)
        r.failed += 1
        fail(d, attempt, "요약에 내보낼 수 없는 문자열이 있어요 (\(p))", &r)
        return false
      }
      // Still there as it was? (doc-delete may have removed it while the model ran.)
      guard let now = reload(d.meta.id), now.meta.status == d.meta.status else { return false }
      let rel: String
      do {
        rel = try writeSummary(file, title: DocDigestText.title(s, d.meta), meta: d.meta, root: root)
      } catch {
        r.problems.append(Problem.writeFailed)
        r.failed += 1
        fail(d, attempt, "요약 파일을 쓰지 못했어요", &r)
        return false
      }
      var m = d.meta
      m.status = .done
      m.summaryFile = rel
      m.reason = nil
      m.updatedAt = Double(ctx.clock.nowMs())
      do {
        try saveMeta(m, attempts: attempt, summaryRoot: root)
        r.done += 1
      } catch {
        // No summary without its document: deleted meanwhile, or its meta cannot be written (then it waits).
        FS.rm(JSPath.join(root, rel))
        if FS.exists(dir) {
          r.problems.append(Problem.writeFailed)
          r.failed += 1
          holdUntil[d.meta.id] = ctx.clock.nowMs() + retryMs
        }
      }
    }
    return false
  }

  // MARK: link imports

  enum Fetched {
    /// The connector run's `claude` cannot start: stop the pass (nothing counted).
    case stop
    /// Settled (rejected or failed), or gone meanwhile: on to the next document.
    case settled
    /// text.md written and meta.json updated: file it now.
    case fetched(Doc)
  }

  /// A link document's page → text.md and meta.json (see the head of this file).
  func fetch(_ d: Doc, url: String, secrets: [String], _ r: inout DocPassResult) async -> Fetched {
    let target: DocLink.Target
    switch DocLink.check(url) {
    case let .ok(t): target = t
    case let .refuse(why):
      // A stored link the rules refuse (edited by hand, or rules tightened since): never fetched, never retried.
      r.failed += 1
      settle(d, .failed, reason: why, attempts: Self.maxAttempts, &r)
      return .settled
    }
    // Its title or link already private: not work material, no run (as for an import's title).
    let found = [d.meta.title, target.url].compactMap { problem($0, secrets: secrets) }
    if found.contains("private-term") {
      r.rejected += 1
      settle(d, .rejected, reason: Self.rejectedReason, attempts: nil, &r)
      return .settled
    }
    if let p = found.first {
      r.failed += 1
      settle(d, .failed, reason: "자료에 비밀값으로 보이는 문자열이 있어요 (\(p)) · 빼고 다시 넣어 주세요", attempts: Self.maxAttempts, &r)
      return .settled
    }
    let attempt = d.attempts + 1
    r.runs += 1
    let page: LinkPage
    do {
      page = try await links.fetch(target)
    } catch let f as LinkFetch.Failure {
      r.problems.append(Problem.fetchFailed)
      r.failed += 1
      fail(d, attempt, f.reason, &r)
      return .settled
    } catch {
      if SessionMemory.isGlobal(error) {
        // No claude to start: nothing about this document. Stop; the passes rest for hub.intervalMin.
        r.runs -= 1
        r.taken -= 1
        r.problems.append(Problem.connectorUnavailable)
        pauseUntil = ctx.clock.nowMs() + retryMs
        return .stop
      }
      r.problems.append(Problem.fetchFailed)
      r.failed += 1
      fail(d, attempt, "\(target.source.label) 페이지를 가져오지 못했어요", &r)
      return .settled
    }
    // Still there as it was? (doc-delete may have removed it while the page came in.)
    guard let now = reload(d.meta.id), now.meta.status == d.meta.status, now.meta.sourceURL == url else { return .settled }
    // The page as for an import's text, before it is kept: a private term is not work material, a secret is never kept.
    let inPage = [page.title ?? "", page.text].compactMap { problem($0, secrets: secrets) }
    if inPage.contains("private-term") {
      r.rejected += 1
      settle(now, .rejected, reason: Self.rejectedReason, attempts: nil, &r)
      return .settled
    }
    if let p = inPage.first {
      r.failed += 1
      settle(now, .failed, reason: "자료에 비밀값으로 보이는 문자열이 있어요 (\(p)) · 빼고 다시 넣어 주세요", attempts: Self.maxAttempts, &r)
      return .settled
    }
    let dir = DocsInbox.docDir(stateDir: ctx.paths.stateDir, id: d.meta.id)
    do {
      try writeText(page.text, dir: dir)
    } catch {
      guard FS.exists(dir) else { return .settled }
      r.problems.append(Problem.writeFailed)
      r.failed += 1
      fail(d, attempt, "가져온 내용을 저장하지 못했어요", &r)
      return .settled
    }
    var m = now.meta
    m.chars = jsLength(page.text)
    if jsStrictEquals(m.title, m.sourceName), let t = page.title { m.title = t }
    m.status = .pending
    m.reason = nil
    m.updatedAt = Double(ctx.clock.nowMs())
    do {
      try saveMeta(m, attempts: nil, truncated: page.truncated)
    } catch {
      // text.md is there: once its meta can be written, the next pass files it.
      if FS.exists(dir) {
        r.problems.append(Problem.writeFailed)
        holdUntil[d.meta.id] = ctx.clock.nowMs() + retryMs
      }
      return .settled
    }
    r.fetched += 1
    return .fetched(reload(d.meta.id) ?? Doc(meta: m, attempts: now.attempts))
  }

  /// A fetched page's text.md (0600), written beside it and renamed. The folder is never created: a deleted document
  /// stays deleted.
  func writeText(_ text: String, dir: String) throws {
    let tmp = JSPath.join(dir, ".text.\(getpid()).tmp")
    FS.rm(tmp)
    try FS.writeFile(tmp, text, mode: 0o600)
    chmod(tmp, 0o600)
    do { try FS.rename(tmp, JSPath.join(dir, DocsInbox.text)) } catch {
      FS.rm(tmp)
      throw error
    }
  }

  /// The model's verdict and summary: one run for a short document; for a long one a run per part (stopping at the first
  /// that is not work) and a merge run.
  func summarise(_ m: DocMeta, _ body: String, _ r: inout DocPassResult) async throws -> Verdict {
    let (parts, truncated) = DocDigestText.chunks(body, size: Self.chunkChars, max: Self.maxChunks)
    if parts.isEmpty { return .noSummary }
    var partial: [DocSummary] = []
    for (i, p) in parts.enumerated() {
      r.runs += 1
      guard let s = try await ask(DocDigestText.prompt(m, text: p, index: i + 1, count: parts.count)), let work = s.work else { return .noSummary }
      if !work { return .notWork }
      partial.append(s)
    }
    if partial.count == 1 { return usable(partial[0]) }
    r.runs += 1
    guard let merged = try await ask(DocDigestText.mergePrompt(m, parts: partial, truncated: truncated)), let work = merged.work else { return .noSummary }
    return work ? usable(merged) : .notWork
  }

  func usable(_ s: DocSummary) -> Verdict { jsTrim(s.summary).isEmpty ? .noSummary : .summary(s) }

  /// One tool-less run with the schema → the summary, nil when the reply is not one.
  func ask(_ prompt: String) async throws -> DocSummary? {
    let out = try await text.run(
      TextRequest(
        prompt: prompt, system: try ctx.persona.render(DocDigestText.template), model: ctx.cfg.hub.docsModel, timeoutSec: 600,
        schema: DocSummary.jsonSchema))
    if let v = out.structured, case .object = v { return DocSummary(json: v).capped() }
    if let v = try? JSONParser.parse(jsTrim(out.text)), case .object = v { return DocSummary(json: v).capped() }
    return nil
  }

  // MARK: writing

  /// A failed run: retried at a later pass while tries are left.
  func fail(_ d: Doc, _ attempt: Int, _ what: String, _ r: inout DocPassResult) {
    let left = attempt < Self.maxAttempts
    settle(d, .failed, reason: what + (left ? " · 다음 회차에 다시 해요 (\(attempt)/\(Self.maxAttempts))" : " (\(Self.maxAttempts)번 시도)"), attempts: attempt, &r)
  }

  /// A document's new status (meta.json rewritten; `attempts` nil keeps the count). A document deleted meanwhile stays
  /// deleted.
  func settle(_ d: Doc, _ status: DocMeta.Status, reason: String?, attempts: Int?, _ r: inout DocPassResult) {
    var m = d.meta
    m.status = status
    m.reason = reason
    m.updatedAt = Double(ctx.clock.nowMs())
    do { try saveMeta(m, attempts: attempts) } catch {
      if FS.exists(DocsInbox.docDir(stateDir: ctx.paths.stateDir, id: d.meta.id)) {
        r.problems.append(Problem.writeFailed)
        holdUntil[d.meta.id] = ctx.clock.nowMs() + retryMs
      }
    }
  }

  /// How long a document whose status could not be written, or a model that could not start, waits: hub.intervalMin.
  var retryMs: Int { max(1, ctx.cfg.hub.intervalMin) * 60_000 }

  /// meta.json (0600), written beside it and renamed. The folder is never created: a deleted document stays deleted.
  /// `truncated` (a link's page): true sets the key the app reads ("일부만 가져왔어요"), false removes it, nil keeps it.
  func saveMeta(_ m: DocMeta, attempts: Int?, summaryRoot: String? = nil, truncated: Bool? = nil) throws {
    var o = m.json.objectValue ?? JSObject()
    if let attempts { o["attempts"] = .number(Double(attempts)) }
    if let summaryRoot { o["summaryRoot"] = .string(summaryRoot) }
    if truncated == true { o["truncated"] = .bool(true) }
    if truncated == false { o.removeValue(forKey: "truncated") }
    let dir = DocsInbox.docDir(stateDir: ctx.paths.stateDir, id: m.id)
    let tmp = JSPath.join(dir, ".meta.\(getpid()).tmp")
    try FS.writeFile(tmp, JSONWriter.stringify(.object(o), indent: 2) + "\n", mode: 0o600)
    chmod(tmp, 0o600)
    do { try FS.rename(tmp, JSPath.join(dir, DocsInbox.meta)) } catch {
      FS.rm(tmp)
      throw error
    }
  }

  /// The summary under <root>/<project>/docs/ (folders made 0700; never through a link), named after its date and title
  /// ("-2", "-3"… when another file has the name; the same name when it holds this document's own earlier summary) → its
  /// path relative to the root.
  func writeSummary(_ body: String, title: String, meta: DocMeta, root: String) throws -> String {
    let docs = JSPath.join(root, meta.project, HubLayout.docsDir)
    // One folder level below the root, whatever the label says ("..", a slash): never anywhere else.
    guard !meta.project.isEmpty, !jsIncludes(meta.project, "/"), JSPath.dirname(JSPath.dirname(docs)) == root else {
      throw BotError("project folder outside the knowledge folder")
    }
    // Every missing folder, from the first one missing down to docs/, is made on its own (0700), and the root and each
    // folder below it must be a real folder (lstat), never a link. What stands above the root is what HubLayout.check
    // vouched for (it refuses a root whose real path differs from the root as typed).
    var above: [String] = []
    var p = JSPath.dirname(root)
    while p != "/", !Self.occupied(p) {
      above.append(p)
      p = JSPath.dirname(p)
    }
    for dir in above.reversed() + [root, JSPath.join(root, meta.project), docs] {
      var st = Darwin.stat()
      if lstat(dir, &st) != 0 {
        guard errno == ENOENT, mkdir(dir, 0o700) == 0, lstat(dir, &st) == 0 else { throw BotError("cannot make a folder in the knowledge folder") }
        chmod(dir, 0o700)
      }
      guard (st.st_mode & S_IFMT) == S_IFDIR else { throw BotError("a link or a file where the knowledge folder needs a folder") }
    }
    let first = DocDigestText.fileName(title: title, date: meta.date, id: meta.id)
    var name = first
    var n = 2
    while Self.occupied(JSPath.join(docs, name)) && DocSummaryFile.id(atPath: JSPath.join(docs, name)) != meta.id {
      name = jsSlice(first, 0, -3) + "-\(n).md"
      n += 1
    }
    let tmp = JSPath.join(docs, ".\(name).\(getpid()).tmp")
    FS.rm(tmp)  // a stale one (or a link) is replaced, never written through
    try FS.writeFile(tmp, body, mode: 0o600)
    chmod(tmp, 0o600)
    do { try FS.rename(tmp, JSPath.join(docs, name)) } catch {
      FS.rm(tmp)
      throw error
    }
    return JSPath.join(meta.project, HubLayout.docsDir, name)
  }

  /// Anything at `p`, a link included (even one pointing nowhere).
  nonisolated static func occupied(_ p: String) -> Bool {
    var st = Darwin.stat()
    return lstat(p, &st) == 0
  }

  // MARK: CLI

  /// `docs status`: the settings, the location verdict and counts by status (no titles, no text).
  public func status() -> String {
    let hub = ctx.cfg.hub
    let verdict: String
    switch location(ctx) {
    case .ok: verdict = "ok"
    case let .warn(m): verdict = "warn (\(m))"
    case let .refuse(m): verdict = "refuse (\(m))"
    }
    let docs = load()
    func count(_ s: DocMeta.Status) -> Int { docs.filter { $0.meta.status == s }.count }
    let retry = docs.filter { $0.meta.status == .failed && $0.attempts < Self.maxAttempts }.count
    return [
      "enabled=\(hub.enabled) · folder=\(HubLayout.root(hub, home: ctx.home) ?? "-") · location=\(verdict) · model=\(hub.docsModel) · maxDocsPerRun=\(hub.maxDocsPerRun)",
      "docs=\(docs.count) · pending=\(count(.pending)) · done=\(count(.done)) · rejected=\(count(.rejected)) · failed=\(count(.failed)) (retry \(retry))",
    ].joined(separator: "\n")
  }

  /// `docs list`: one line per document, oldest first: id, date, kind, project, status, title, and for a link import its
  /// host (never the whole link) (tab-separated).
  public func listLines() -> [String] {
    load().map { d in
      var cols = [d.meta.id, d.meta.date, d.meta.kind.rawValue, d.meta.project, d.meta.status.rawValue, Knowledge.collapse(d.meta.title)]
      if let url = d.meta.sourceURL {
        if case let .ok(t) = DocLink.check(url) { cols.append(t.host) } else { cols.append(Knowledge.collapse(d.meta.sourceName)) }
      }
      return cols.joined(separator: "\t")
    }
  }
}
