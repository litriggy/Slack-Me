import SlackMeKit

// site-publish.ts: renders the shared review website (A's ReviewPages.renderSite) and publishes it to its claude.ai
// artifact. The artifacts tool is offered only to sessions the Claude Code daemon starts, so a short `claude --bg`
// session publishes: it may only look up the configured artifact, read the rendered file and publish that exact file
// to it (`slackme-guard site`, reading the SiteExpectation); a PostToolUse hook (`slackme-guard site-result`) records
// what publish_files returned. The page is rendered here in code, so the publishing model never writes a word of it.

/// How the last publish went (site-publish.ts SiteState): links are only handed out for a page that is up to date
/// and shared. Kept as read (TS casts whatever JSON is there).
public struct SiteState: Sendable, Equatable {
  public var value: JSONValue
  public var ok: Bool { jsTruthy(value["ok"]) }
  public var read: JSONValue? { value["read"] }
}

@BotActor
public final class SitePublisher {
  nonisolated public static let tool = "mcp__claude-artifacts__"
  public let ctx: ReviewContext
  let pages: (any ReviewPages)?
  let text: (any TextEngine)?
  /// The poll for the publish result: every 2 s, 45 times (tests shorten both).
  public var pollInterval: Duration = .seconds(2)
  public var pollAttempts = 45
  private var chain: Task<Void, Never>?

  public init(ctx: ReviewContext, pages: (any ReviewPages)?, text: (any TextEngine)?) {
    self.ctx = ctx
    self.pages = pages
    self.text = text
  }

  nonisolated private func log(_ scope: String, _ parts: String...) { Log.write(scope, parts) }

  /// review/site (the publisher session also runs here: publish_files only attaches files its session may read).
  public var siteDir: String { JSPath.join(ctx.paths.reviewDir, "site") }
  public var siteFile: String { JSPath.join(siteDir, "index.html") }
  public var expectFile: String { SiteExpectation.file(stateDir: ctx.paths.stateDir) }
  public var resultFile: String { SiteExpectation.resultFile(stateDir: ctx.paths.stateDir) }
  public var stateFile: String { ctx.paths.state("site-state.json") }

  // MARK: site state

  public func siteState() -> SiteState? {
    guard let text = try? FS.readText(stateFile), let v = try? JSONParser.parse(text) else { return nil }
    return SiteState(value: v)
  }

  func setSiteState(ok: Bool, read: JSONValue?, why: String? = nil) {
    var o = JSObject()
    o["ok"] = .bool(ok)
    if let read { o["read"] = read }
    o["at"] = .number(Double(ctx.nowMs()))
    if let why { o["why"] = .string(why) }
    try? FS.writeFile(stateFile, JSONWriter.stringify(.object(o)), mode: 0o600)
  }

  /// shareableSiteLink: the section link, only when the last publish succeeded and other people can open the page.
  public func shareableLink(_ cfg: Config, repo: String, number: Int) -> String? {
    guard let s = siteState(), s.ok, let read = s.read, jsTruthy(read), read != .string("owner") else { return nil }
    return SitePages.link(cfg.review.site, repo: repo, number: number)
  }

  // MARK: building

  /// Older results have no diagram data: add it once (stored back into every job holding that result).
  func ensureDiagrams(_ entries: inout [SiteEntry]) async throws {
    for k in entries.indices {
      let missing = entries[k].result.findings.enumerated().filter { !ReviewGuard.goodFlow($0.element.flowKo) }
      if missing.isEmpty { continue }
      guard let text else { throw BotError("text engine not wired (A's TextEngine: BotAssembly passes it)") }
      let prompt = JSONWriter.stringify(.array(missing.map { i, f in
        ["i": .number(Double(i)), "title": .string(f.titleKo), "why": .string(f.whyKo), "comment": .string(f.bodyEn)]
      }))
      let r = try await text.run(TextRequest(prompt: prompt, system: ReviewPrompts.diagramSystem, model: "sonnet", timeoutSec: 180))
      let out = try ReviewAnalysis.extractJson(r.text)
      var findings = entries[k].result.findings
      for it in try SitePublisher.items(out["items"]) {
        if it.isNull { throw BotError("Cannot read properties of null (reading 'i')", name: "TypeError") }
        guard let i = SitePublisher.index(it["i"], count: findings.count) else { continue }
        let raw = it["flow_ko"].present
        guard raw == nil || raw?.arrayValue != nil else { throw BotError("(it.flow_ko ?? []).map is not a function", name: "TypeError") }
        let flow = Array((raw?.arrayValue ?? []).map { jsTrim(jsToString($0)) }.filter { !$0.isEmpty }.prefix(6))
        findings[i].flowKo = ReviewGuard.goodFlow(flow) ? flow : nil  // no diagram beats a garbled one
        if findings[i].fixKo == nil, jsTruthy(it["fix_ko"]) { findings[i].fixKo = jsToString(it["fix_ko"]) }
      }
      entries[k].result.findings = findings
      let e = entries[k]
      try ctx.store.mutate { jobs in
        for n in jobs.indices {
          var j = ReviewJob(json: jobs[n])
          guard var r = j.result, jsStrictEquals(j.repo, e.repo), j.number == e.number, r.reviewedAt == e.result.reviewedAt else { continue }
          r.findings = e.result.findings
          j.result = r
          jobs[n] = ReviewStore.merge(jobs[n], j.json)
        }
      }
    }
  }

  /// `for (const it of out.items ?? [])`: an array's elements; a string iterates (and every element misses `.i`);
  /// anything else is not iterable.
  static func items(_ v: JSONValue?) throws -> [JSONValue] {
    switch v {
    case nil, .null?: return []
    case let .array(a)?: return a
    case .string?: return []
    default: throw BotError("out.items is not iterable", name: "TypeError")
    }
  }

  /// `e.result.findings[it.i]`: an integer index or its canonical string form, in range.
  static func index(_ v: JSONValue?, count: Int) -> Int? {
    switch v {
    case let .number(n)?: return n >= 0 && n < Double(count) && n.rounded(.towardZero) == n ? Int(n) : nil
    case let .string(s)?: return JSObject.arrayIndex(s).flatMap { Int($0) < count ? Int($0) : nil }
    default: return nil
    }
  }

  /// buildSite: renders the page from the review store into review/site/index.html. nil when it must not leave.
  public func buildSite() async throws -> (html: String, entries: Int)? {
    guard let pages else { throw BotError("site renderer not wired (A's ReviewPages: BotAssembly passes it)") }
    var all = SitePages.entries(from: ctx.store.jobs())
    do { try await ensureDiagrams(&all) } catch { log("site", "도해 보강 실패:", jsSlice(jsMessage(error), 0, 200)) }
    // One review with a suspicious string is left off; it must not freeze the page for every later review.
    let secrets = ctx.knownSecrets()
    let terms = ctx.privateTerms()
    let entries = all.filter { e in
      guard let leak = Egress.problem(JSONWriter.stringify(e.result.json), secrets: secrets, privateTerms: terms) else { return true }
      log("site", "\(e.repo)#\(e.number) 는 사이트에서 뺌: 민감 정보로 보이는 문자열 (\(leak))")
      return false
    }
    let html = pages.renderSite(entries, updatedAtMs: ctx.nowMs())
    if let leak = ctx.egressProblem(html) {
      log("site", "게시 차단: 민감 정보로 보이는 문자열 (\(leak))")
      return nil
    }
    try FS.mkdirp(siteDir)
    try FS.writeFile(siteFile, html)
    return (html, entries.count)
  }

  // MARK: publishing

  /// The publisher session's argv (`claude --bg …`), byte-identical to site-publish.ts startPublisher.
  public func publisherArgv(slug: String) -> [String] {
    let a = SitePublisher.tool
    let settings = HookCommand.settingsJSON([
      HookCommand.guardHook(.site, matcher: "\(a).*", binary: ctx.guardBinary, dataRoot: ctx.paths.dataRoot, args: [expectFile]),
      HookSpec(
        event: "PostToolUse", matcher: "\(a)publish_files",
        command: HookCommand.command(.siteResult, binary: ctx.guardBinary, dataRoot: ctx.paths.dataRoot, args: [resultFile]), timeout: 30,
        onFailure: nil),
    ])
    return [
      "--bg", "--model", "haiku", "--permission-mode", "dontAsk",
      "--allowedTools", ["\(a)get_artifact", "\(a)list_files", "\(a)publish_files", "\(a)guide", "Read(/\(siteDir)/**)", "ToolSearch"].joined(separator: ","),
      "--disallowedTools", "Bash,Write,Edit,MultiEdit,NotebookEdit,WebFetch,WebSearch,Agent,Task,Skill,Monitor",
      "--settings", settings,
      "--", ReviewPrompts.publisher(slug: slug, siteFile: siteFile),
    ]
  }

  private static let sessionId = JSRegex("claude (?:logs|attach|stop) ([0-9a-f]{8})")

  /// execFile: a non-zero exit (or the timeout) rejects with "Command failed: <file> <args>\n<stderr>".
  private func run(_ args: [String], cfg: Config, cwd: String? = nil, timeoutMs: Int, claude: String? = nil) async throws -> (stdout: String, stderr: String) {
    let exe = claude ?? ClaudeCLI.executable(cfg, home: ctx.home)
    let r = try await ProcessRunner.run(ProcessSpec(
      exe, args, environment: ctx.connectorEnv(), cwd: cwd, timeout: .milliseconds(timeoutMs), registry: ctx.children))
    if r.exitCode != 0 || r.timedOut { throw BotError("Command failed: \(([exe] + args).joined(separator: " "))\n\(r.stderrText)") }
    return (r.stdoutText, r.stderrText)
  }

  /// Starts the publisher session; returns its short id.
  /// `claude`: the hook gate's checked claude file (nil: ClaudeCLI.executable).
  func startPublisher(slug: String, cfg: Config, claude: String? = nil) async throws -> String {
    try FS.mkdirp(siteDir)
    let (stdout, stderr) = try await run(publisherArgv(slug: slug), cfg: cfg, cwd: siteDir, timeoutMs: 60_000, claude: claude)
    guard let id = SitePublisher.sessionId.exec("\(stdout)\n\(stderr)")?[1] else {
      throw BotError("게시 세션을 시작하지 못함: \(jsSlice(stdout + stderr, 0, 200))")
    }
    return id
  }

  private static let nonAlnum = JSRegex("[^A-Za-z0-9]", "g")
  private static let deniedPublic = JSRegex("publish_files has been denied")
  private static let readPublic = JSRegex(#""read\\?":\\?"public"#)
  private static let denied = JSRegex("has been denied")

  /// Why the publisher session gave up, read from its own transcript (~/.claude/projects/<site dir>/<id>…jsonl).
  public func publisherFailure(_ id: String) -> String {
    let dir = JSPath.join(ctx.home, ".claude", "projects", SitePublisher.nonAlnum.replace(siteDir, with: "-"))
    if let files = try? FS.readdir(dir), let f = files.first(where: { jsStartsWith($0, id) && jsEndsWith($0, ".jsonl") }),
      let text = try? FS.readText(JSPath.join(dir, f))
    {
      if SitePublisher.deniedPublic.test(text) && SitePublisher.readPublic.test(text) {
        return "공개(public) 페이지는 사람 확인 없이는 바뀌지 않아요 — Share 범위를 조직으로 바꿔 주세요"
      }
      if SitePublisher.denied.test(text) { return "게시 권한이 거절됨" }
    }
    return "게시 결과를 받지 못함"
  }

  /// publishSite: renders the site from the review store and publishes it. Serialized; the page URL or nil.
  public func publish(_ cfg: Config) async throws -> String? {
    let prev = chain
    let next = Task { @BotActor () -> Result<String?, any Error> in
      await prev?.value
      do { return .success(try await self.publishOnce(cfg)) } catch { return .failure(error) }
    }
    chain = Task { _ = await next.value }
    return try await next.value.get()
  }

  private static let refusedText = JSRegex(#""is_?[Ee]rror"\s*:\s*true|refused|conflict"#, "i")
  private static let versionKey = JSRegex(#""version""#)
  private static let readEscaped = JSRegex(#"\\"read\\":\\"(\w+)\\""#)
  private static let readPlain = JSRegex(#""read":"(\w+)""#)

  func publishOnce(_ cfg: Config) async throws -> String? {
    guard let site = cfg.review.site else { return nil }
    // Wave 2 (review H2): the publisher may only publish the one page because its site-guard hook runs; it starts the
    // claude file the hook canary checked.
    let cleared = await ctx.hookCheck()
    if let why = cleared.problem { throw BotError("사이트 게시를 시작하지 않음 — 가드 훅을 믿을 수 없음: \(why)") }
    guard let built = try await buildSite() else { return nil }
    let exp = SiteExpectation(slug: site.slug, path: siteFile, sha: Egress.sha(built.html), createdAt: Double(ctx.nowMs()))
    try FS.writeFile(expectFile, JSONWriter.stringify(exp.json), mode: 0o600)
    FS.rm(resultFile)
    let id = try await startPublisher(slug: site.slug, cfg: cfg, claude: cleared.executable)
    do {
      let url = try await awaitResult(site: site, entries: built.entries, id: id)
      await stopPublisher(id, cfg: cfg)
      return url
    } catch {
      await stopPublisher(id, cfg: cfg)
      throw error
    }
  }

  private func awaitResult(site: Config.ReviewSite, entries: Int, id: String) async throws -> String? {
    for _ in 0..<pollAttempts {
      try? await Task.sleep(for: pollInterval)
      guard FS.exists(resultFile) else { continue }
      let res = try JSONParser.parse(try FS.readText(resultFile))
      // JSON.stringify(res.response): a missing key gives undefined, and the regexes below then throw in TS.
      guard let response = res["response"] else { throw BotError("Cannot read properties of undefined (reading 'match')", name: "TypeError") }
      let text = JSONWriter.stringify(response)
      if SitePublisher.refusedText.test(text) && !SitePublisher.versionKey.test(text) {
        log("site", "게시 거절:", jsSlice(text, 0, 200))
        continue  // the session may retry once after a conflict
      }
      let read = SitePublisher.readEscaped.exec(text)?[1] ?? SitePublisher.readPlain.exec(text)?[1]
      setSiteState(ok: true, read: read.map { .string($0) })
      log("site", "리뷰 사이트 게시 (\(entries)건, 공유: \(read ?? "?")): \(site.url)")
      return site.url
    }
    let why = publisherFailure(id)
    setSiteState(ok: false, read: siteState()?.read, why: why)
    log("site", "게시 실패: \(why)")
    return nil
  }

  private func stopPublisher(_ id: String, cfg: Config) async {
    _ = try? await run(["stop", id], cfg: cfg, timeoutMs: 30_000)
    _ = try? await run(["rm", id], cfg: cfg, timeoutMs: 30_000)
  }
}
