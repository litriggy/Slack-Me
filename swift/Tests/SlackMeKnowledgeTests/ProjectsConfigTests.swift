// 설정 › 프로젝트 (`projects`, Swift only): parsed strictly; the work folders and the commit authors the bot reads come
// from the projects and the older knowledge keys together; a member's names pull in only commits by that exact author.
// FAKE names, folders and addresses only.
import Foundation
import SlackMeKnowledge
import SlackMeTesting
import Testing

@Suite("프로젝트 설정")
struct ProjectsConfigTests {
  @Test("projects: parsed in order (names trimmed, lists defaulted); a missing, blank or repeated name, an unknown key or a bad value refused")
  func parse() throws {
    let c = try ConfigLoader.parse(
      text: #"{"projects":[{"name":" Shop ","dirs":["~/work/shop"],"repos":["shop"],"channels":["C0FAKE001"],"members":["Alice: alice-gh"]},{"name":"Ops"}]}"#)
    #expect(c.projects == [
      .init(name: "Shop", dirs: ["~/work/shop"], repos: ["shop"], channels: ["C0FAKE001"], members: ["Alice: alice-gh"]), .init(name: "Ops"),
    ])
    #expect(try ConfigLoader.parse(text: "{}").projects.isEmpty)
    for bad in [
      #"{"projects":[{"repos":["shop"]}]}"#, #"{"projects":[{"name":"  "}]}"#, #"{"projects":[{"name":"Shop"},{"name":"shop"}]}"#,
      #"{"projects":[{"name":"Shop","surprise":1}]}"#, #"{"projects":[{"name":"Shop","dirs":"~/work"}]}"#, #"{"projects":{"name":"Shop"}}"#,
    ] {
      #expect(throws: (any Error).self, "\(bad)") { try ConfigLoader.parse(text: bad) }
    }
    #expect(ConfigRisk.core.contains { $0.paths.contains("projects") }, "who and what is private material: a change asks first")
  }

  @Test("the work folders: every project's, then the older knowledge.chatDecisions.projects, each once")
  func workRoots() throws {
    let c = try ConfigLoader.parse(
      text: #"{"knowledge":{"chatDecisions":{"projects":["~/a","~/b"]}},"projects":[{"name":"X","dirs":["~/b","~/c"]},{"name":"Y","dirs":["~/c","~/d"]}]}"#)
    #expect(c.workRoots == ["~/b", "~/c", "~/d", "~/a"])
    #expect(try ConfigLoader.parse(text: #"{"knowledge":{"chatDecisions":{"projects":["~/a"]}}}"#).workRoots == ["~/a"], "the older key alone still counts")
    #expect(try ConfigLoader.parse(text: "{}").workRoots.isEmpty)
  }

  @Test("commit authors: the older knowledge.teamAuthors as written, then each member's name and spellings matched whole")
  func authorPatterns() throws {
    let c = try ConfigLoader.parse(
      text: #"{"knowledge":{"teamAuthors":["dana"]},"projects":[{"name":"X","members":["Bob Lee: bob@example.com, b.lee","dana"]},{"name":"Y","members":["Bob Lee"]}]}"#)
    #expect(c.commitAuthorPatterns == ["dana", "^Bob Lee <", "<bob@example[.]com>", "^b[.]lee <", "^dana <"])
    #expect(PersonEntry.gitLiteral("a.b*c[d]e$f^g+h?(i){j}|k\\l") == "a[.]b[*]c[[]d[]]e[$]f\\^g[+]h[?][(]i[)][{]j[}][|]k[\\\\]l")
    #expect(PersonEntry.parse(" Bob : x, , y ")! == ("Bob", ["x", "y"]) && PersonEntry.parse(": x") == nil && PersonEntry.parse("  ") == nil)
  }

  @Test("a member's names pull in only that exact author's commits (git log --author)")
  func gitMatchesWhole() async throws {
    let dir = try TempDataRoot.makeTempDir("slackme-authors-")
    defer { FS.rm(dir, recursive: true) }
    let env = ["PATH": "/usr/bin:/bin", "HOME": dir, "GIT_CONFIG_NOSYSTEM": "1", "GIT_COMMITTER_NAME": "FAKE", "GIT_COMMITTER_EMAIL": "fake@example.com"]
    func git(_ args: [String], author: (String, String)? = nil) async throws -> String {
      var e = env
      if let author { (e["GIT_AUTHOR_NAME"], e["GIT_AUTHOR_EMAIL"]) = author }
      let r = try await ProcessRunner.run(ProcessSpec("git", args, environment: e, cwd: dir, timeout: .seconds(60)))
      guard r.exitCode == 0 else { throw BotError("git \(args.joined(separator: " ")): \(r.stderrText)") }
      return r.stdoutText
    }
    _ = try await git(["init", "--quiet", "--initial-branch=main"])
    let authors = [
      ("Bob Lee", "bob@example.com"), ("Bob Leeson", "bl@example.com"), ("Jim Bob Lee", "jim@example.com"), ("b.lee", "q@example.com"),
      ("bxlee", "r@example.com"), ("Robert", "fakebob@example.net"), ("Rob", "fakebob@example.network"), ("Xavier", "xfakebob@example.net"),
    ]
    for a in authors { _ = try await git(["commit", "--quiet", "--allow-empty", "-m", "by \(a.0)"], author: a) }
    let c = try ConfigLoader.parse(text: #"{"projects":[{"name":"X","members":["Bob Lee: fakebob@example.net, b.lee"]}]}"#)
    let args = HistoryExportText.logArgs(dir: dir, authors: c.commitAuthorPatterns).map { $0 == "--format=@@@%n### %ad %h %an%n%s%n%n%b" ? "--format=%an" : $0 }
    let found = Set(jsSplit(jsTrim(try await git(args)), "\n"))
    #expect(found == ["Bob Lee", "b.lee", "Robert"], "the whole name, the whole address; never a longer name, another address or a dot as any character")
  }
}
