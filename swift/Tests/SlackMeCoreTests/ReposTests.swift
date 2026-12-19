// Agent C: repos.ts with local temp git repos only (a bare "origin" in a temp dir; `gh` is a stub that clones it) and a
// fixture HOME, so git never reads the owner's config and nothing touches a network.
import Foundation
@testable import SlackMeCore
import SlackMeTesting
import Testing

/// A bare origin with commits on main, a working clone to commit from, and a fixture HOME.
private struct GitWorld {
  let base: String
  var home: String { JSPath.join(base, "home") }
  var origin: String { JSPath.join(base, "origin.git") }
  var work: String { JSPath.join(base, "work") }

  var env: [String: String] {
    [
      "PATH": "/usr/bin:/bin", "HOME": home, "GIT_CONFIG_NOSYSTEM": "1", "GIT_AUTHOR_NAME": "FAKE", "GIT_AUTHOR_EMAIL": "fake@example.com",
      "GIT_COMMITTER_NAME": "FAKE", "GIT_COMMITTER_EMAIL": "fake@example.com", "ORIGIN": origin,
    ]
  }

  @discardableResult
  func git(_ cwd: String?, _ args: [String], date: String = "2026-01-14T10:00:00Z") async throws -> String {
    var e = env
    e["GIT_AUTHOR_DATE"] = date
    e["GIT_COMMITTER_DATE"] = date
    let r = try await ProcessRunner.run(ProcessSpec("git", args, environment: e, cwd: cwd, timeout: .seconds(60), registry: nil))
    guard r.exitCode == 0 else { throw BotError("git \(args.joined(separator: " ")): \(r.stderrText)") }
    return jsTrim(r.stdoutText)
  }

  static func make() async throws -> GitWorld {
    let w = GitWorld(base: try TempDataRoot.makeTempDir("slackme-git-"))
    try FS.mkdirp(w.home)
    try await w.git(nil, ["init", "--quiet", "--bare", "--initial-branch=main", w.origin])
    try await w.git(nil, ["clone", "--quiet", w.origin, w.work])
    try await w.commit("README.md", "first\n")
    return w
  }

  /// One commit pushed to origin/main; its abbreviated sha.
  @discardableResult
  func commit(_ file: String, _ text: String, date: String = "2026-01-14T10:00:00Z") async throws -> String {
    try FS.writeFile(JSPath.join(work, file), text)
    try await git(work, ["add", file])
    try await git(work, ["commit", "--quiet", "-m", "change \(file)"], date: date)
    try await git(work, ["push", "--quiet", "origin", "HEAD:main"])
    return try await git(work, ["log", "-1", "--format=%h"])
  }

  func remove() { FS.rm(base, recursive: true) }
}

private let spec = Config.Repo(name: "example-repo", slug: "example-org/example-repo", branch: "main")

@Suite("repos", .serialized)
@BotActor
struct ReposTests {
  @Test("an existing clone is fetched and hard-reset to origin when stale; the head is the sha and commit day")
  func fetchAndReset() async throws {
    let world = try await GitWorld.make()
    defer { world.remove() }
    let root = try TempDataRoot(copyFixture: false)
    defer { root.remove() }
    let clone = JSPath.join(root.paths.reposDir, "example-repo")
    try await world.git(nil, ["clone", "--quiet", world.origin, clone])
    let clock = FakeClock(1_768_446_245_678)
    let syncer = RepoSyncer(paths: root.paths, childEnv: world.env, clock: clock, log: LogLines().log)
    let first = try await syncer.sync([spec], maxAgeSec: 3600, force: true)
    let sha1 = try await world.git(clone, ["log", "-1", "--format=%h"])
    #expect(first == [RepoHead(name: "example-repo", slug: "example-org/example-repo", branch: "main", sha: sha1, date: "2026-01-14")])
    #expect(try JSONParser.parse(try FS.readText(root.paths.state("repo-fetch.json"))) == ["example-repo": .number(1_768_446_245_678)])

    let sha2 = try await world.commit("b.txt", "two\n", date: "2026-01-15T09:00:00Z")
    try FS.writeFile(JSPath.join(clone, "junk.txt"), "local junk")
    clock.advance(60_000)
    let fresh = try await syncer.sync([spec], maxAgeSec: 3600, force: false)
    #expect(fresh.first?.sha == sha1, "fetched a minute ago: the cached checkout")
    #expect(FS.exists(JSPath.join(clone, "junk.txt")))
    clock.advance(3_600_000)
    let stale = try await syncer.sync([spec], maxAgeSec: 3600, force: false)
    #expect(stale.first?.sha == sha2 && stale.first?.date == "2026-01-15")
    #expect(!FS.exists(JSPath.join(clone, "junk.txt")), "git clean -fdq")
  }

  @Test("no clone yet: `gh repo clone <slug> <dir> -- --branch <b> --single-branch` in the connector env, once for concurrent callers")
  func cloneOnce() async throws {
    let world = try await GitWorld.make()
    defer { world.remove() }
    let root = try TempDataRoot(copyFixture: false)
    defer { root.remove() }
    let stubs = try StubCLI()
    defer { stubs.remove() }
    try stubs.install("gh", responses: [StubResponse()], extraScript: #"sleep 0.3; /usr/bin/git clone --quiet --branch main --single-branch "$ORIGIN" "$4""#)
    var botEnv = world.env
    botEnv["PATH"] = stubs.path(after: "/usr/bin:/bin")
    botEnv["SLACK_BOT_TOKEN"] = "xoxb-FAKE0000000000-x"
    botEnv["CLAUDE_CODE_OAUTH_TOKEN"] = "sk-ant-oat01-FAKE000000000000"
    let logs = LogLines()
    let syncer = RepoSyncer(paths: root.paths, childEnv: ChildEnvs.connector(env: BotEnv(botEnv)), log: logs.log)
    async let a = syncer.sync([spec], maxAgeSec: 3600, force: false)
    async let b = syncer.sync([spec], maxAgeSec: 0, force: true)
    let (ha, hb) = try await (a, b)
    #expect(ha == hb && ha.count == 1)
    let calls = stubs.calls("gh")
    #expect(calls.count == 1, "the second caller shared the in-flight sync")
    let dir = JSPath.join(root.paths.reposDir, "example-repo")
    #expect(calls.first?.arguments == ["repo", "clone", "example-org/example-repo", dir, "--", "--branch", "main", "--single-branch"])
    #expect(calls.first?.environment["SLACK_BOT_TOKEN"] == nil && calls.first?.environment["CLAUDE_CODE_OAUTH_TOKEN"] == nil, "connector env: no secrets")
    #expect(logs.lines == ["[repos] clone example-org/example-repo"])
  }

  @Test("a failed fetch answers from the cached checkout and says so")
  func cachedOnFailure() async throws {
    let world = try await GitWorld.make()
    defer { world.remove() }
    let root = try TempDataRoot(copyFixture: false)
    defer { root.remove() }
    let clone = JSPath.join(root.paths.reposDir, "example-repo")
    try await world.git(nil, ["clone", "--quiet", world.origin, clone])
    try await world.git(clone, ["remote", "set-url", "origin", JSPath.join(world.base, "missing.git")])
    let logs = LogLines()
    let syncer = RepoSyncer(paths: root.paths, childEnv: world.env, log: logs.log)
    let heads = try await syncer.sync([spec], maxAgeSec: 0, force: true)
    #expect(heads.first?.sha == (try await world.git(clone, ["log", "-1", "--format=%h"])))
    let line = try #require(logs.lines.first)
    #expect(jsStartsWith(line, "[repos] fetch failed for example-org/example-repo, using cached checkout: Command failed: git fetch --quiet --prune origin main\n"), "\(line)")
    #expect(!FS.exists(root.paths.state("repo-fetch.json")), "a failed fetch is not a fetch")
  }

  @Test("Promise.all: one repo failing rejects the sync, the others still finish; the next call runs again")
  func firstFailure() async throws {
    let world = try await GitWorld.make()
    defer { world.remove() }
    let root = try TempDataRoot(copyFixture: false)
    defer { root.remove() }
    try await world.git(nil, ["clone", "--quiet", world.origin, JSPath.join(root.paths.reposDir, "example-repo")])
    let stubs = try StubCLI()
    defer { stubs.remove() }
    try stubs.install("gh", responses: [StubResponse(stderr: "GraphQL: Could not resolve to a Repository\n", exitCode: 1)])
    var env = world.env
    env["PATH"] = stubs.path(after: "/usr/bin:/bin")
    let clock = FakeClock(1_768_446_245_678)
    let syncer = RepoSyncer(paths: root.paths, childEnv: env, clock: clock, log: LogLines().log)
    let broken = Config.Repo(name: "broken", slug: "example-org/broken")
    await #expect(throws: BotError("Command failed: gh repo clone example-org/broken \(JSPath.join(root.paths.reposDir, "broken")) -- --branch main --single-branch\nGraphQL: Could not resolve to a Repository\n")) {
      try await syncer.sync([broken, spec], maxAgeSec: 0, force: true)
    }
    for _ in 0..<50 where !FS.exists(root.paths.state("repo-fetch.json")) { try await Task.sleep(for: .milliseconds(20)) }
    #expect(try JSONParser.parse(try FS.readText(root.paths.state("repo-fetch.json")))["example-repo"] != nil, "the other repo still synced")
    _ = try? await syncer.sync([broken], maxAgeSec: 0, force: true)
    #expect(stubs.calls("gh").count == 2, "no stuck in-flight sync")
  }

  @Test("promiseAll keeps the order of the tasks, not of their completion")
  func order() async throws {
    let slow = Task<Int, any Error> {
      try await Task.sleep(for: .milliseconds(60))
      return 1
    }
    let fast = Task<Int, any Error> { 2 }
    #expect(try await promiseAll([slow, fast]) == [1, 2])
    #expect(try await promiseAll([Task<Int, any Error>]()) == [])
  }
}
