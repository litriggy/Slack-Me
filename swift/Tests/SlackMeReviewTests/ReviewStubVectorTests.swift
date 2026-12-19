// review-stubs / review-github / review-docs / review-site.jsonl (scripts/parity/review-stubs.ts): the same recording
// stub script and the same origin repo on both sides; what the Swift code makes the stubs see (gh/git/claude argv,
// stdin, cwd, the Docs expectation) must equal what the TS code made them see, after the shared normalisation.
// The stage runs are A's (SEAMS L3): here a recording ReviewEngine replays the TS stubs' canned output, and what E
// hands it (prompt, model, schema, cwd, hooks, the job files at that moment) is compared with the TS stage argv.
import Darwin
import Foundation
import os
import SlackMeReview
import SlackMeTesting
import Testing

let FIXED_NOW = 1_768_446_245_678
private let basePath = "/usr/bin:/bin:/usr/sbin:/sbin"

/// One scratch world: a data root, a home, the origin repo, stub sets per case.
@BotActor
final class StubWorld {
  let root: TempDataRoot
  let home: String
  let work: String
  let origin: String
  let realGit: String
  let stub: String
  let gitEnv: [String: String]
  let clock = FakeClock(FIXED_NOW)
  private var seq = 0

  init(setup v: Vector) throws {
    root = try TempDataRoot()
    home = JSPath.join(root.base, "home")
    try FS.mkdirp(home)
    work = JSPath.join(root.paths.stateDir, "e2e")
    origin = JSPath.join(work, "origin")
    realGit = try #require(ProcessRunner.resolveExecutable("git", path: basePath))
    stub = v["stub"]?.stringValue ?? ""
    var g: [String: String] = [:]
    for (k, x) in v["gitEnv"]?.objectValue ?? JSObject() { g[k] = x.stringValue ?? "" }
    gitEnv = g
    try FS.mkdirp(work)
  }

  deinit { root.remove() }

  var paths: Paths { root.paths }

  func mat(_ s: String, rec: String = "", resp: String = "") -> String {
    var out = s
    for (k, x) in [("{rec}", rec), ("{resp}", resp), ("{git}", realGit), ("{origin}", origin), ("{state}", paths.stateDir), ("{data}", paths.dataRoot)] {
      out = jsSplit(out, k).joined(separator: x)
    }
    return out
  }

  /// The environment the bot would have: the case's stubs first on PATH, a scratch HOME, git kept off system config.
  func env(bin: String) -> BotEnv {
    var e = gitEnv
    e["PATH"] = "\(bin):\(basePath)"
    e["HOME"] = home
    e["LANG"] = "en_US.UTF-8"
    e["SLACKME_DATA_ROOT"] = paths.dataRoot
    e["SLACKME_TEST_STATE_DIR"] = paths.stateDir
    return BotEnv(e)
  }

  func runSetup(_ script: String) async throws {
    var e = gitEnv
    e["PATH"] = basePath
    e["HOME"] = home
    let r = try await ProcessRunner.run(ProcessSpec("/bin/sh", ["-c", mat(script)], environment: e))
    #expect(r.exitCode == 0, "setup: \(r.stderrText)")
  }

  /// A fresh stub set for one case (bin, rec, resp) from the vector's responses.
  func stubs(_ responses: JSONValue?, names: [String] = ["gh", "git", "claude", "agy"]) throws -> Case {
    let base = JSPath.join(work, "case\(seq)")
    seq += 1
    let c = Case(world: self, base: base)
    try FS.mkdirp(c.bin)
    try FS.mkdirp(c.rec)
    for n in names {
      try FS.writeFile(JSPath.join(c.bin, n), mat(stub, rec: c.rec, resp: c.resp), mode: 0o755)
      chmod(JSPath.join(c.bin, n), 0o755)
    }
    for (n, list) in responses?.objectValue ?? JSObject() {
      try FS.mkdirp(JSPath.join(c.resp, n))
      for (i, r) in (list.arrayValue ?? []).enumerated() {
        let f = { (ext: String) in JSPath.join(c.resp, n, "\(i).\(ext)") }
        if let sh = r["sh"]?.stringValue { try FS.writeFile(f("sh"), mat(sh, rec: c.rec, resp: c.resp)) }
        if let out = r["out"]?.stringValue { try FS.writeFile(f("out"), out) }
        if let err = r["err"]?.stringValue { try FS.writeFile(f("err"), err) }
        if let code = r["code"]?.numberValue { try FS.writeFile(f("code"), jsNumberToString(code)) }
      }
    }
    return c
  }

  func ctx(_ c: Case, pack: PackDescription = .none) throws -> ReviewContext {
    let cfg = try root.config()
    let env = env(bin: c.bin)
    return ReviewContext(
      paths: paths, env: env, clock: clock, pack: pack, persona: PersonaContext(cfg: cfg, env: env), guardBinary: "/fake/MacOS/slackme-guard",
      home: home)
  }

  private static func realpath(_ p: String) -> String {
    guard let r = Darwin.realpath(p, nil) else { return p }
    defer { free(r) }
    return String(cString: r)
  }

  /// Physical → logical dirs, then the shared argv normalisation (as the TS side does).
  func norm(_ s: String) -> String { normArgv([s])[0] }
  func normArgv(_ a: [String]) -> [String] {
    let tags = [(StubWorld.realpath(paths.stateDir), paths.stateDir), (StubWorld.realpath(paths.dataRoot), paths.dataRoot)]
    return Vectors.normalizeArgv(a.map { s in tags.reduce(s) { x, t in t.0 == t.1 ? x : jsSplit(x, t.0).joined(separator: t.1) } }, paths: paths)
  }
}

/// One case's stub dirs and what got recorded.
struct Case: Sendable {
  let base: String
  let bin: String
  let rec: String
  let resp: String
  init(world: StubWorld, base: String) {
    self.base = base
    bin = JSPath.join(base, "bin")
    rec = JSPath.join(base, "rec")
    resp = JSPath.join(base, "resp")
  }

  struct Call {
    var argv: [String]
    var cwd: String
    var stdin: String?
    var docsExpectFile: String
    var expect: String?
  }

  func calls(_ name: String) -> [(index: Int, dir: String)] {
    let dir = JSPath.join(rec, name)
    return ((try? FS.readdir(dir)) ?? []).compactMap(Int.init).sorted().map { ($0, JSPath.join(dir, "\($0)")) }
  }

  func read(_ dir: String, _ f: String) -> String? { try? FS.readText(JSPath.join(dir, f)) }

  @BotActor
  func recorded(_ name: String, world: StubWorld) -> [Call] {
    calls(name).compactMap { _, c in
      guard let argvText = read(c, "argv") else { return nil }  // pre-made placeholder dirs record nothing
      var argv = jsSplit(argvText, "\u{0}")
      argv.removeLast()
      return Call(
        argv: world.normArgv(argv), cwd: world.norm(jsTrim(read(c, "cwd") ?? "")), stdin: read(c, "stdin"),
        docsExpectFile: world.norm(read(c, "docs_expect_file") ?? ""), expect: read(c, "expect"))
    }
  }
}

/// A ReviewEngine that records what E asks for and replays the TS stubs' canned output as a real ProcessResult.
final class RecordingEngine: ReviewEngine, Sendable {
  struct Seen: Sendable {
    var request: ReviewStageRequest
    var files: [String: String]?
    var listing: String?
    var links: String?
  }
  let resp: String
  private let state = OSAllocatedUnfairLock(initialState: (seen: [Seen](), counters: [String: Int]()))
  init(resp: String) { self.resp = resp }
  var seen: [Seen] { state.withLock { $0.seen } }

  func run(_ r: ReviewStageRequest) async throws -> ModelOutput {
    let name = r.stage == .adversarial ? "agy" : "claude"
    let n = state.withLock { s in
      let n = s.counters[name, default: 0]
      s.counters[name] = n + 1
      return n
    }
    var seen = Seen(request: r)
    let cwd = r.cwd ?? r.jobDir
    if r.stage == .adversarial {
      var files: [String: String] = [:]
      for f in (try? FS.readdir(cwd)) ?? [] { files[f] = try? FS.readText(JSPath.join(cwd, f)) }
      seen.files = files
    }
    if r.stage == .codeReview {
      let sh = { (cmd: String) async throws -> String in
        try await ProcessRunner.run(ProcessSpec("/bin/sh", ["-c", cmd], environment: ["PATH": basePath], cwd: cwd)).stdoutText
      }
      seen.listing = try await sh("find . -name .git -prune -o -print | LC_ALL=C sort")
      seen.links = try await sh("find . -name .git -prune -o -type l -print")
    }
    let done = seen
    state.withLock { $0.seen.append(done) }
    let f = { (ext: String) in JSPath.join(self.resp, name, "\(n).\(ext)") }
    let out = try await ProcessRunner.run(ProcessSpec(
      "/bin/sh", ["-c", #"[ -f "$1" ] && cat "$1"; [ -f "$2" ] && cat "$2" >&2; c=0; [ -f "$3" ] && c=$(cat "$3"); exit $c"#, "sh", f("out"), f("err"), f("code")],
      environment: ["PATH": basePath]))
    return ModelOutput(text: "", raw: out)
  }
}

private func report(_ bad: [String]) -> Comment { "\(bad.count) differ:\n\(bad.prefix(4).joined(separator: "\n\n"))" }

private func diff(_ label: String, _ actual: JSONValue, _ expected: JSONValue, canonicalise: Bool = false) -> String? {
  let a = canonicalise ? canonical(actual) : actual
  let e = canonicalise ? canonical(expected) : expected
  if Vectors.same(a, e) { return nil }
  // Show where they part: 300 UTF-16 units either side of the first difference.
  let x = Array(JSONWriter.stringify(e).utf16)
  let y = Array(JSONWriter.stringify(a).utf16)
  var i = 0
  while i < min(x.count, y.count) && x[i] == y[i] { i += 1 }
  let from = max(0, i - 300)
  let win = { (u: [UInt16]) in jsString(utf16: u[min(from, u.count)..<min(i + 300, u.count)]) }
  return "\(label) (first difference at \(i))\n  expected: …\(win(x))…\n  actual:   …\(win(y))…"
}

@Suite("review e2e vectors (stub CLIs, local git)", .serialized)
@BotActor
struct ReviewStubVectorTests {
  // MARK: runReview

  @Test("review.ts runReview: gh/git argv, job files, sparse checkout, what each stage gets, failure file, result")
  func runReview() async throws {
    let vectors = try Vectors.load("review-stubs")
    let setup = try #require(vectors.first { $0.fn == "setup" })
    let w = try StubWorld(setup: setup)
    try await w.runSetup(setup["setup"]?.stringValue ?? "")
    // The same commits on both sides: the vectors name them.
    let rev = { (ref: String) async throws -> String in
      jsTrim(try await ProcessRunner.run(ProcessSpec(w.realGit, ["-C", w.origin, "rev-parse", ref], environment: ["PATH": basePath])).stdoutText)
    }
    #expect(try await rev("refs/pull/7/head") == setup.output["headSha"]?.stringValue)
    #expect(try await rev("main") == setup.output["baseSha"]?.stringValue)

    var bad: [String] = []
    let base = try w.root.config()
    for v in vectors where v.fn == "runReview" {
      let name = v["name"]?.stringValue ?? ""
      let store = ReviewStore(stateDir: w.paths.stateDir)
      FS.rm(store.file)
      FS.rm(w.paths.state("agy-last-failure.json"))
      if let jobs = v["store"], !jobs.isNull { try store.store.write(["jobs": jobs]) }
      let names = v["noAgy"]?.boolValue == true ? ["gh", "git", "claude"] : ["gh", "git", "claude", "agy"]
      let c = try w.stubs(v["responses"], names: names)
      let ctx = try w.ctx(c)
      var cfg = base
      let rv = v["review"]?.objectValue ?? JSObject()
      if let x = rv["maxDiffKb"]?.intValue { cfg.review.maxDiffKb = x }
      if let x = rv["agyFullCheckout"]?.boolValue { cfg.review.agyFullCheckout = x }
      if let x = rv["codeReviewLevel"]?.stringValue { cfg.review.codeReviewLevel = Config.CodeReviewLevel(rawValue: x)! }
      if let x = rv["agyModel"]?.stringValue { cfg.review.agyModel = x }
      if let x = rv["claudeModel"]?.stringValue { cfg.review.claudeModel = x }
      if let x = rv["timeoutMin"]?.intValue { cfg.review.timeoutMin = x }
      let engine = RecordingEngine(resp: c.resp)
      let runner = ReviewRunner(ctx: ctx, engine: engine, github: GitHubPoster(ctx: ctx, cachedLogin: "fake-owner-login"))
      let job = ReviewJob(json: v["job"] ?? .null)
      let result: JSONValue
      do {
        result = try await runner.run(job, cfg: cfg).json
      } catch {
        result = ["error": .string(jsMessage(error)), "user": .bool(error is ReviewUserError)]
      }
      let o = v.output
      bad += [diff("\(name) gh", .array(c.recorded("gh", world: w).map { ["argv": .array($0.argv.map { .string($0) }), "stdin": .optional($0.stdin)] }), o["gh"] ?? .null)].compactMap { $0 }
      bad += [diff("\(name) git", .array(c.recorded("git", world: w).map { .array($0.argv.map { .string($0) }) }), o["git"] ?? .null)].compactMap { $0 }
      let seen = engine.seen
      let stageA: [JSONValue] = seen.filter { $0.request.stage == .adversarial }.map { s in
        let r = s.request
        var files = JSObject()
        for k in Array((s.files ?? [:]).keys).jsSorted() { files[k] = .string(w.norm(s.files![k]!)) }
        return [
          "prompt": .string(w.norm(r.prompt)), "model": .string(r.model),
          "printTimeout": .string("\(r.timeout.components.seconds)s"), "addDir": .optional(r.extraDirs.first.map(w.norm)), "cwd": .string(w.norm(r.cwd ?? "")),
          "files": .object(files),
        ]
      }
      let stageB: [JSONValue] = seen.filter { $0.request.stage == .codeReview }.map { s in
        [
          "prompt": .string(s.request.prompt), "model": .string(s.request.model),
          "settings": .string(Vectors.normalizeArgv(["--settings", HookCommand.settingsJSON(s.request.hooks)], paths: w.paths)[1]),
          "cwd": .string(w.norm(s.request.cwd ?? "")), "listing": .optional(s.listing), "links": .optional(s.links),
        ]
      }
      let stageC: [JSONValue] = seen.filter { $0.request.stage == .verify }.map { s in
        ["system": .string(s.request.system), "model": .string(s.request.model), "prompt": .string(w.norm(s.request.prompt)), "cwd": .string(w.norm(s.request.cwd ?? ""))]
      }
      bad += [
        diff("\(name) stageA", .array(stageA), o["stageA"] ?? .null),
        diff("\(name) stageB", .array(stageB), o["stageB"] ?? .null),
        diff("\(name) stageC", .array(stageC), o["stageC"] ?? .null),
      ].compactMap { $0 }
      // Stage B's guard: exactly one review-bash hook on Bash (a missing guard is the dangerous failure).
      for s in seen where s.request.stage == .codeReview {
        #expect(s.request.hooks.count == 1 && s.request.hooks[0].matcher == "Bash" && HookCommand.parse(s.request.hooks[0].command)?.sub == .reviewBash)
        // The untrusted checkout: no agent settings/instructions anywhere, and the PR's symlink is a plain file.
        let listing = jsSplit(s.listing ?? "", "\n")
        for banned in ["./.claude", "./.claude/settings.json", "./CLAUDE.md", "./CLAUDE.local.md", "./.mcp.json", "./sub/CLAUDE.md"] {
          #expect(!listing.contains(banned), "\(name): \(banned) checked out")
        }
        #expect(listing.contains("./link") && (s.links ?? "").isEmpty, "\(name): PR symlinks check out as plain files")
      }
      let failFile = w.paths.state("agy-last-failure.json")
      var failure: JSONValue = .null
      if let text = try? FS.readText(failFile), case var .object(f) = try JSONParser.parse(text) {
        f["at"] = "<at>"
        failure = .string(w.norm(JSONWriter.stringify(.object(f), indent: 1)))
      }
      bad += [
        diff("\(name) agyFailure", failure, o["agyFailure"] ?? .null),
        diff("\(name) jobDirLeft", .bool(FS.exists(JSPath.join(w.paths.reviewDir, "jobs", job.id))), o["jobDirLeft"] ?? .null),
        diff("\(name) result", result, o["result"] ?? .null, canonicalise: true),
      ].compactMap { $0 }
    }
    #expect(bad.isEmpty, report(bad))
  }

  // MARK: postGithubReview

  @Test("review.ts postGithubReview / deletePendingReview: gh argv and the review body on stdin, per case")
  func github() async throws {
    let vectors = try Vectors.load("review-github")
    let setup = try #require(try Vectors.load("review-stubs").first { $0.fn == "setup" })
    let w = try StubWorld(setup: setup)
    var bad: [String] = []
    for v in vectors {
      let c = try w.stubs(["gh": v["gh"] ?? []])
      let ctx = try w.ctx(c)
      let poster = GitHubPoster(ctx: ctx, cachedLogin: "fake-owner-login")
      let out: JSONValue
      if v.fn == "deletePendingReview" {
        try await poster.deletePending(repo: v["repo"]?.stringValue ?? "", number: v["number"]?.intValue ?? 0, id: v["id"]?.numberValue ?? 0)
        out = .null
      } else {
        let result = v["result"].flatMap { $0.isNull ? nil : ReviewResult(json: $0) }
        let job = ReviewJob(id: "x", repo: "example-org/example-repo", number: 7, requester: "u", channel: "c", threadTs: "", createdAt: 0, status: .posting, result: result)
        do {
          out = try await poster.post(job, docUrl: v["docUrl"]?.stringValue, pending: v["pending"]?.boolValue ?? false).json
        } catch {
          out = ["error": .string(jsMessage(error))]
        }
      }
      let gh: JSONValue = .array(c.recorded("gh", world: w).map { ["argv": .array($0.argv.map { .string($0) }), "stdin": .optional($0.stdin)] })
      let actual: JSONValue = v.fn == "deletePendingReview" ? ["gh": gh] : ["gh": gh, "out": out]
      if let d = diff("\(v.location) \(v["name"]?.stringValue ?? v.fn)", actual, v.output) { bad.append(d) }
    }
    #expect(bad.isEmpty, report(bad))
  }

  // MARK: addToReviewDoc

  @Test("docs.ts addToReviewDoc: the writer's argv, stdin, cwd, DOCS_EXPECT_FILE and expectation, per case")
  func docs() async throws {
    let vectors = try Vectors.load("review-docs")
    let setup = try #require(try Vectors.load("review-stubs").first { $0.fn == "setup" })
    let w = try StubWorld(setup: setup)
    let cfg = try w.root.config()
    var bad: [String] = []
    for v in vectors {
      FS.rm(DocsExpectation.file(stateDir: w.paths.stateDir))
      let c = try w.stubs(["claude": v["claude"] ?? []])
      let writer = DocsWriter(ctx: try w.ctx(c))
      let d = v["doc"] ?? .null
      let doc = Config.ReviewDoc(id: d["id"]?.stringValue ?? "", bodyId: d["bodyId"]?.stringValue ?? "", anchorId: d["anchorId"]?.stringValue, url: d["url"]?.stringValue ?? "")
      let out: JSONValue
      do {
        out = .bool(try await writer.addToReviewDoc(doc, markdown: v["markdown"]?.stringValue ?? "", cfg: cfg))
      } catch {
        out = ["error": .string(jsMessage(error))]
      }
      let calls: JSONValue = .array(c.recorded("claude", world: w).map { x in
        [
          "argv": .array(x.argv.map { .string($0) }), "cwd": .string(x.cwd), "stdin": .optional(x.stdin), "docsExpectFile": .string(x.docsExpectFile),
          "expect": .optional(x.expect),
        ]
      })
      if let dd = diff("\(v.location) \(v["name"]?.stringValue ?? "")", ["claude": calls, "out": out], v.output) { bad.append(dd) }
    }
    #expect(bad.isEmpty, report(bad))
  }

  // MARK: publishSite

  @Test("site-publish.ts publishSite: diagram text run, publisher argv/cwd, expectation, site state, store")
  func site() async throws {
    let v = try #require(try Vectors.load("review-site").first)
    let setup = try #require(try Vectors.load("review-stubs").first { $0.fn == "setup" })
    let w = try StubWorld(setup: setup)
    var cfg = try w.root.config()
    let s = v["site"] ?? .null
    cfg.review.site = .init(slug: s["slug"]?.stringValue ?? "", url: s["url"]?.stringValue ?? "")
    try ReviewStore(stateDir: w.paths.stateDir).store.write(["jobs": v["store"] ?? []])
    let c = try w.stubs(["claude": v["claude"] ?? []])
    try FS.mkdirp(JSPath.join(c.rec, "claude", "0"))  // TS's first claude call is the diagram run (here: the TextEngine)
    let text = FakeLLM()
    let diagramOut = try JSONParser.parse(jsTrim((v["claude"]?.arrayValue?.first?["out"]?.stringValue) ?? ""))
    text.onText { _ in ModelOutput(text: diagramOut["result"]?.stringValue ?? "") }
    let ctx = try w.ctx(c)
    let publisher = SitePublisher(ctx: ctx, pages: FakeReviewPages(html: "<html>fake site</html>"), text: text)
    publisher.pollInterval = .milliseconds(10)
    let out: JSONValue
    do {
      out = .optional(try await publisher.publish(cfg))
    } catch {
      out = ["error": .string(jsMessage(error))]
    }
    let o = v.output
    var bad: [String] = []
    let diagram: [JSONValue] = text.calls.compactMap {
      guard case let .text(r) = $0 else { return nil }
      return ["system": .string(r.system), "model": .string(r.model), "prompt": .string(r.prompt)]
    }
    #expect(text.calls.allSatisfy { if case let .text(r) = $0 { r.timeoutSec == 180 } else { false } })
    let publisherCalls: [JSONValue] = c.recorded("claude", world: w).map { x in
      ["argv": .array(x.argv.map { .string($0) }), "cwd": .string(x.argv.first == "--bg" ? x.cwd : "<not compared>"), "stdin": .optional(x.stdin)]
    }
    let expected = (o["publisher"]?.arrayValue ?? []).map { e -> JSONValue in
      guard case var .object(x) = e else { return e }
      if x["argv"]?.arrayValue?.first?.stringValue != "--bg" { x["cwd"] = "<not compared>" }  // stop/rm: TS ran them in its cwd
      return .object(x)
    }
    let exp = try #require(SiteExpectation(json: try JSONParser.parse(try FS.readText(SiteExpectation.file(stateDir: w.paths.stateDir)))))
    let expJson: JSONValue = [
      "slug": .string(exp.slug), "path": .string(w.norm(exp.path)), "shaMatchesFile": .bool(exp.sha == sha256Hex(bytes: try FS.readFile(exp.path))),
      "createdAt": .number(exp.createdAt),
    ]
    let state = try JSONParser.parse(try FS.readText(w.paths.state("site-state.json")))
    let storeAfter: JSONValue = .array(ReviewStore(stateDir: w.paths.stateDir).jobs().map { j in
      ["id": .string(j.id), "findings": j.result.map { .array($0.findings.map(\.json)) } ?? .null]
    })
    bad += [
      diff("diagram", .array(diagram), o["diagram"] ?? .null),
      diff("publisher", .array(publisherCalls), .array(expected)),
      diff("expect", expJson, o["expect"] ?? .null),
      diff("siteState", state, o["siteState"] ?? .null),
      diff("storeAfter", storeAfter, o["storeAfter"] ?? .null, canonicalise: true),
      diff("out", out, o["out"] ?? .null),
    ].compactMap { $0 }
    #expect(bad.isEmpty, report(bad))
  }
}
