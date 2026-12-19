// Agent A (renderers): writeTour against real git in local temp repos only (never a network remote) and a stub gh;
// Render.Pages as Kit's ReviewPages.
import Darwin
import Foundation
import SlackMeKnowledge
import SlackMeTesting
import Testing

/// Two local repos: `origin` (base commit, head commit, then head2 made after cloning) and `clone` (base + head).
private struct Repos {
  let work: String
  let stub: StubCLI
  var origin: String { JSPath.join(work, "origin") }
  var clone: String { JSPath.join(work, "clone") }
  /// git without the user's config, fixed identity and dates.
  var env: [String: String] {
    [
      "PATH": stub.path(), "HOME": work, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_AUTHOR_NAME": "FAKE Dev",
      "GIT_AUTHOR_EMAIL": "dev@example.com", "GIT_COMMITTER_NAME": "FAKE Dev", "GIT_COMMITTER_EMAIL": "dev@example.com",
      "GIT_AUTHOR_DATE": "2026-01-02T03:04:05Z", "GIT_COMMITTER_DATE": "2026-01-02T03:04:05Z",
    ]
  }
  var base = ""
  var head = ""
  var head2 = ""

  init() async throws {
    work = try TempDataRoot.makeTempDir("slackme-tour-")
    stub = try StubCLI()
    try FS.mkdirp(origin)
    try await git(origin, ["init", "-q", "-b", "main"])
    try await git(origin, ["config", "uploadpack.allowAnySHA1InWant", "true"])
    try write("src/app/service.ts", (["export class OrderService {", "  async placeOrder(id: string) {", "    check(id);"] + (1...30).map { "    step\($0)();" } + ["  }", "}"]).joined(separator: "\n") + "\n")
    try write("README.md", "# example\n")
    try await git(origin, ["add", "-A"])
    try await git(origin, ["commit", "-q", "-m", "base"])
    base = try await rev()
    try write("src/app/service.ts", (["export class OrderService {", "  async placeOrder(id: string) {", "    check(id);", "    charge(id); // <b>&</b>"] + (1...30).map { "    step\($0)();" } + ["  }", "}"]).joined(separator: "\n") + "\n")
    try write("src/app/new.ts", "export function fresh() {\n  return 1;\n}\n")
    try await git(origin, ["add", "-A"])
    try await git(origin, ["commit", "-q", "-m", "head"])
    head = try await rev()
    try await run(["clone", "-q", origin, clone], cwd: work)
    try write("src/app/new.ts", "export function fresh() {\n  return 2;\n}\n")
    try await git(origin, ["commit", "-q", "-am", "head2"])
    head2 = try await rev()
  }

  func write(_ rel: String, _ text: String) throws {
    let p = JSPath.join(origin, rel)
    try FS.mkdirp(JSPath.dirname(p))
    try FS.writeFile(p, text)
  }

  @discardableResult
  func run(_ args: [String], cwd: String) async throws -> String {
    let r = try await ProcessRunner.run(ProcessSpec("git", args, environment: env, cwd: cwd, timeout: .seconds(60)))
    guard r.exitCode == 0 else { throw BotError("git \(args.joined(separator: " ")): \(r.stderrText)") }
    return r.stdoutText
  }

  @discardableResult
  func git(_ cwd: String, _ args: [String]) async throws -> String { try await run(args, cwd: cwd) }

  func rev() async throws -> String { jsTrim(try await git(origin, ["rev-parse", "HEAD"])) }

  func remove() {
    FS.rm(work, recursive: true)
    stub.remove()
  }
}

private func result(head: String, baseSha: String?, findings: [ReviewFinding]) -> ReviewResult {
  ReviewResult(
    pr: PrInfo(
      title: "Charge on order <now>", url: "https://github.com/example-org/example-repo/pull/7", author: "dev", headSha: head, baseSha: baseSha,
      base: "main", additions: 4, deletions: 1, isDraft: false, files: ["src/app/service.ts", "src/app/new.ts"]),
    summaryKo: "고칠 게 하나 있어요.", summaryEn: "", findings: findings, dropped: [], approveBlockers: [],
    stats: .init(agyOk: true, agyCandidates: 1, codeReviewOk: true, truncated: false, minutes: 3), reviewedAt: 1_767_323_045_000)
}

private func mode(_ p: String) throws -> mode_t { try FS.stat(p).mode }

@Suite("render: writeTour (local git repos, stub gh)")
struct RenderWriteTourTests {
  @Test("writeTour: fetches a head the clone lacks, asks gh for a base it was not given, writes 0600 into a 0700 dir")
  func writeTour() async throws {
    let repos = try await Repos()
    let root = try TempDataRoot()
    defer {
      repos.remove()
      root.remove()
    }
    try repos.stub.install("gh", responses: [StubResponse(stdout: "\(repos.base)\n")])
    let finding = ReviewFinding(path: "src/app/service.ts", line: 4, severity: .major, titleKo: "결제가 두 번 될 수 있어요", bodyEn: "", whyKo: "`charge` 전에 확인이 없어요", inline: true, flowKo: ["주문", "중복 결제"], fixKo: "멱등 키를 쓰세요")
    let r = result(head: repos.head2, baseSha: nil, findings: [finding])
    let pages = Render.Pages(
      paths: root.paths, site: .init(name: "Alex", nameI: "Alex가", timeZone: TimeZone(identifier: "UTC")!), collation: Locale(identifier: "en_US"), childEnv: repos.env)
    let dir = JSPath.join(root.base, "tours")
    let file = try await pages.writeTour(job: ReviewJob(json: ["id": "1", "repo": "example-org/example-repo", "number": 7]), result: r, dir: dir, base: nil, clone: repos.clone)

    #expect(file == JSPath.join(dir, "example-repo-7-\(jsSlice(repos.head2, 0, 7)).html"))
    #expect(try mode(file) == 0o600 && mode(dir) == 0o700)
    #expect(repos.stub.calls("gh").map(\.arguments) == [["api", "repos/example-org/example-repo/pulls/7", "--jq", ".base.sha"]])
    _ = try await repos.git(repos.clone, ["cat-file", "-e", "\(repos.head2)^{commit}"])  // fetched by sha

    // The page is renderTour(buildTour(…)) over the same clone, with vendor/pr-tour's highlight.js.
    let env = repos.env
    let clone = repos.clone
    let git: Render.Tour.Git = { args in
      let out = try await ProcessRunner.run(ProcessSpec("git", args, environment: env, cwd: clone, timeout: .seconds(60)))
      guard out.exitCode == 0 else { throw BotError("git failed") }
      return out.stdoutText
    }
    let tour = try await Render.Tour.build(repo: "example-org/example-repo", number: 7, result: r, base: repos.base, collation: Locale(identifier: "en_US"), git: git)
    let vendor = JSPath.join(root.paths.codeRoot, "vendor", "pr-tour")
    let html = try Render.Tour.render(tour, hljs: try FS.readText(JSPath.join(vendor, "highlight.min.js")), license: try FS.readText(JSPath.join(vendor, "highlight.LICENSE")))
    #expect(try FS.readText(file) == html)
    #expect(tour.steps.map(\.kind) == [.overview, .finding])
    #expect(tour.steps[1].outside == false && tour.steps[1].rows.contains { $0.hit && $0.text == "    charge(id); // <b>&</b>" })
    #expect(tour.steps[0].files?.map(\.path) == ["src/app/new.ts", "src/app/service.ts"])
    #expect(tour.steps[0].methods?.first?.items.first?.name == "placeOrder", "the finding names its enclosing method")
    #expect(html.contains("charge(id); // &lt;b&gt;&amp;&lt;/b&gt;") && !html.contains("<b>&</b>"))
  }

  @Test("writeTour: a stored base is used as is (no gh); a clone that is not there fails like execFileSync")
  func storedBaseAndMissingClone() async throws {
    let repos = try await Repos()
    let root = try TempDataRoot()
    defer {
      repos.remove()
      root.remove()
    }
    try repos.stub.install("gh", responses: [StubResponse(exitCode: 1)])
    let pages = Render.Pages(paths: root.paths, site: .init(name: "Alex", nameI: "Alex가", timeZone: .gmt), collation: Locale(identifier: "en_US"), childEnv: repos.env)
    let job = ReviewJob(json: ["id": "2", "repo": "example-org/example-repo", "number": 8])
    let file = try await pages.writeTour(job: job, result: result(head: repos.head, baseSha: repos.base, findings: []), dir: nil, base: nil, clone: repos.clone)
    #expect(file == JSPath.join(root.paths.stateDir, "review-tours", "example-repo-8-\(jsSlice(repos.head, 0, 7)).html"))
    #expect(repos.stub.calls("gh").isEmpty)
    await #expect(throws: BotError("spawnSync git ENOENT")) {
      _ = try await pages.writeTour(job: job, result: result(head: repos.head, baseSha: repos.base, findings: []), dir: nil, base: nil, clone: JSPath.join(repos.work, "FAKE-missing"))
    }
  }

  @Test("Render.Pages is Kit's ReviewPages: renderSite is site.ts renderSite with the principal, pack texts and time zone")
  func pagesRenderSite() throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    var pack = PackDescription.none
    pack.texts = [(key: "siteTitle", text: "팀 리뷰")]
    let pages: any ReviewPages = Render.Pages(paths: root.paths, config: try root.config(), env: root.env(["LANG": "ko_KR.UTF-8"]), pack: pack, timeZone: .gmt)
    let entry = SiteEntry(repo: "example-org/example-repo", number: 7, status: .awaitingApproval, result: result(head: "abc1234def", baseSha: nil, findings: []))
    let html = pages.renderSite([entry], updatedAtMs: 1_767_323_045_000)
    #expect(html == Render.Site.render([entry], updatedAtMs: 1_767_323_045_000, context: .init(name: "Alex", nameI: "Alex가", texts: ["siteTitle": "팀 리뷰"], timeZone: .gmt)))
    #expect(html.contains("<title>팀 리뷰</title>") && html.contains("GitHub 게시 대기 (Alex 확인 전)") && html.contains("마지막 갱신 2026-01-02"))
  }

  @Test("tours: the latest review of every PR that has a result, newest first (cli.ts tours)")
  func latestPerPR() {
    let r = result(head: "h", baseSha: nil, findings: [])
    func job(_ id: String, _ repo: String, _ n: Int, _ withResult: Bool) -> ReviewJob {
      var j = ReviewJob(json: ["id": .string(id), "repo": .string(repo), "number": .number(Double(n))])
      j.result = withResult ? r : nil
      return j
    }
    let jobs = [job("1", "o/a", 1, true), job("2", "o/b", 2, true), job("3", "o/a", 1, true), job("4", "o/c", 3, false), job("5", "o/b", 2, false)]
    #expect(Render.Tour.latestPerPR(jobs).map(\.id) == ["3", "2"])
  }
}
