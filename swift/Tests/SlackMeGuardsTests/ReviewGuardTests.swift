// Ported from test/review.test.ts (review bash ×2, docs guard, egress check) plus the hook wrappers
// (review-bash-guard.ts, docs-guard.ts, site-guard.ts, site-result.ts).
import Foundation
import SlackMeGuards
import SlackMeTesting
import Testing

private let NOW = 1_768_446_245_678

@Suite("review guards")
struct ReviewGuardTests {
  // TS: review bash guard: read-only git and stdin filters pass
  @Test("review bash guard: read-only git and stdin filters pass")
  func bashAllowed() {
    for c in [
      "git diff origin/HEAD...review/pr-7-a1b2c3d4 --stat",
      "git rev-parse review/pr-7-a1b2c3d4 && git diff origin/HEAD...review/pr-7-a1b2c3d4 --stat",
      "git show 1a2b3c4:src/app/service.ts | sed -n 25,70p; git show 1a2b3c4:src/app/a.ts | head -40",
      #"git grep -n "OrderService\|^import \|loadItems(" 1a2b3c4 -- src/app/service.ts | head -60"#,
      "git log --oneline -5 2>/dev/null",
      "git show HEAD@{1} --stat",
      "git branch --show-current",
      "git log -p -- src/app/x.ts | grep -n -C 3 foo | wc -l",
      "git log -p | grep -n -e foo -e bar",
      "git log --format=%H -n 3 --since=2.weeks",
    ] {
      #expect(ReviewBash.problem(c) == nil, "\(c)")
    }
  }

  // TS: review bash guard: escapes are blocked
  @Test("review bash guard: escapes are blocked")
  func bashBlocked() {
    for c in [
      "git diff --no-index /dev/null /Users/x/.env",
      "git diff --no-ind a b",
      "cat /etc/passwd",
      "git -C / log",
      "git -c core.pager=sh log",
      "git log; rm -rf x",
      "git show HEAD:../../.env",
      "git log $(whoami)",
      "git log `id`",
      #"git log "$HOME""#,
      "git log | cat /etc/passwd",
      "git log | grep x /etc/passwd",
      "git log | sed -n '1w /tmp/x'",
      "git diff --output=/tmp/x",
      "git grep -O x",
      "git log > /tmp/x",
      "git log < /etc/passwd",
      "git branch -D main",
      "git diff {--no-index,x} a b",
      "git log ~/.ssh",
      "git log & sleep 1",
      "sed -n 1p /etc/passwd",
      "git push origin main",
      "git fetch origin",
      "FOO=1 git log",
      "git log 'unterminated",
      "git log | grep -e x /Users/x/.env",
      "git log | grep x /Users/x/.env",
      "git log | grep -l x",
      "git blame --contents=/Users/x/.env src/app/service.ts",
      "git blame --contents /Users/x/.env src/app/service.ts",
      "git log -1 --format=x --foo=~/.ssh/id_rsa",
      "git log -1 --output=out.txt",
    ] {
      #expect(ReviewBash.problem(c) != nil, "\(c)")
    }
  }

  // TS: docs guard: only the expected insert into the expected doc
  @Test("docs guard: only the expected insert into the expected doc")
  func docsGuard() throws {
    let content = "## example-repo #7 · x\n\n| a | b |\n| --- | --- |"
    let exp: JSONValue = ["docId": "doc1", "bodyId": "node1", "anchorId": "s.21", "sha": .string(Egress.sha(content)), "createdAt": .number(Double(NOW))]
    let op: JSONValue = [
      "op": "insert", "target": ["kind": "blocks", "ids": ["s.21"]], "side": "after", "source": ["from": ["kind": "inline", "content": .string(content)], "as": "markdown"],
    ]
    let good: JSObject = ["ref": ["object": "node", "id": "node1"], "engine": "prose", "container": ["kind": "project", "id": "doc1"], "payload": ["ops": [op]]]
    let U = "mcp__claude_ai_Claude_Docs__update"
    func problem(_ tool: String, _ input: JSObject, _ e: JSONValue?, now: Int = NOW) throws -> String? {
      try DocsPolicy.problem(toolName: .string(tool), input: .object(input), expectation: e, nowMs: now)
    }
    func with(_ key: String, _ v: JSONValue) -> JSObject {
      var o = good
      o[key] = v
      return o
    }
    func withExp(_ key: String, _ v: JSONValue) -> JSONValue {
      var o = exp.objectValue!
      o[key] = v
      return .object(o)
    }
    #expect(try problem(U, good, exp) == nil)
    #expect(try problem(U, with("payload", .string(JSONWriter.stringify(good["payload"]!))), exp) == nil)  // payload sent as a string
    #expect(try problem("mcp__claude_ai_Claude_Docs__delete", good, exp) != nil)
    #expect(try problem("mcp__claude_ai_Claude_Docs__batch", good, exp) != nil)
    #expect(try problem(U, with("container", ["kind": "project", "id": "other"]), exp) != nil)
    #expect(try problem(U, with("ref", ["object": "node", "id": "other"]), exp) != nil)
    var editedOp = op.objectValue!
    editedOp["source"] = ["from": ["kind": "inline", "content": .string("\(content)\n추가")], "as": "markdown"]
    #expect(try problem(U, with("payload", ["ops": [.object(editedOp)]]), exp) != nil)
    #expect(try problem(U, with("payload", ["ops": [op, op]]), exp) != nil)
    var replace = op.objectValue!
    replace["op"] = "replace"
    #expect(try problem(U, with("payload", ["ops": [.object(replace)]]), exp) != nil)
    #expect(try problem(U, good, withExp("used", true)) != nil)
    #expect(try problem(U, good, withExp("createdAt", .number(Double(NOW - 11 * 60_000)))) != nil)
    #expect(try problem(U, good, nil) != nil)
  }

  // TS: egress check: secrets and private terms never leave, hashes do
  @Test("egress check: secrets and private terms never leave, hashes do")
  func egress() {
    // Secret-shaped strings are built at run time and carry FAKE (the public privacy scan exempts only those).
    let secret = ["sk", "secret", "FAKE"].joined(separator: "-") + "-1234567890"
    #expect(Egress.problem("tx 0x" + String(repeating: "ab", count: 32) + " and kid 0x" + String(repeating: "cd", count: 32), secrets: [secret], privateTerms: ["zzfakesidezz"]) == nil)
    #expect(Egress.problem("-----BEGIN " + "OPENSSH PRIVATE" + " KEY-----", secrets: [], privateTerms: []) == "pem-private-key")
    #expect(Egress.problem("token " + ["xoxb", "1234567890", "FAKEabcdef"].joined(separator: "-"), secrets: [], privateTerms: []) == "token-pattern")
    #expect(Egress.problem("leak \(secret) here", secrets: [secret], privateTerms: []) == "known-secret")
    #expect(Egress.problem("about ZzFakeSideZz project", secrets: [], privateTerms: ["zzfakesidezz"]) == "private-term")
  }
}

/// The docs/site hook wrappers through `slackme-guard` (in-process).
@Suite("docs / site / review-bash hooks")
struct HookWrapperTests {
  @Test("docs hook: allows the expected insert once (rewrites {...exp, used: true}), blocks without an expectation")
  func docsHook() throws {
    let dir = try TempDataRoot.makeTempDir("slackme-docs-")
    defer { FS.rm(dir, recursive: true) }
    let file = DocsExpectation.file(stateDir: dir)
    let content = "본문"
    try FS.writeFile(file, #"{"docId":"doc1","bodyId":"node1","sha":""# + Egress.sha(content) + #"","createdAt":"# + "\(NOW)" + #","extra":"kept"}"#, mode: 0o600)
    let op: JSONValue = ["op": "insert", "target": ["kind": "root"], "side": "end", "source": ["from": ["kind": "inline", "content": .string(" \(content) ")], "as": "markdown"]]
    let ev: JSONValue = ["tool_name": "mcp__claude_ai_Claude_Docs__update", "tool_input": ["ref": ["object": "node", "id": "node1"], "container": ["kind": "project", "id": "doc1"], "payload": ["ops": [op]]]]
    let clock = FakeClock(NOW)
    let env = [DocsExpectation.envVar: file]
    #expect(GuardTest.cli(["docs", "--data-root", dir], event: ev, env: env, clock: clock) == GuardCLI.Outcome(exitCode: 0))
    #expect(try FS.readText(file) == #"{"docId":"doc1","bodyId":"node1","sha":""# + Egress.sha(content) + #"","createdAt":"# + "\(NOW)" + #","extra":"kept","used":true}"#)
    #expect(GuardTest.cli(["docs"], event: ev, env: env, clock: clock) == GuardCLI.Outcome(exitCode: 2, stderr: "docs-guard: 예정된 문서 쓰기가 없습니다."), "once")
    #expect(GuardTest.cli(["docs"], event: ev, env: [:], clock: clock).stderr == "docs-guard: 예정된 문서 쓰기가 없습니다.", "no DOCS_EXPECT_FILE")
    #expect(GuardTest.cli(["docs"], event: ["tool_name": "mcp__claude_ai_Claude_Docs__read"], env: env, clock: clock).stderr
      == "docs-guard: mcp__claude_ai_Claude_Docs__read 은(는) 허용되지 않습니다 (update 한 번만).")
    #expect(GuardTest.cli(["docs"], event: [:], env: env, clock: clock).stderr == "docs-guard: undefined 은(는) 허용되지 않습니다 (update 한 번만).")
    #expect(GuardTest.cli(["docs"], "null", env: env, clock: clock).stderr == "docs-guard: 가드 오류라 막았습니다: Cannot read properties of null (reading 'tool_name')")
  }

  @Test("docs hook: stricter than TS — an expectation without createdAt never opens the guard")
  func docsHookIncompleteExpectation() throws {
    let dir = try TempDataRoot.makeTempDir("slackme-docs-")
    defer { FS.rm(dir, recursive: true) }
    let file = DocsExpectation.file(stateDir: dir)
    try FS.writeFile(file, #"{"docId":"doc1","bodyId":"node1","sha":""# + Egress.sha("x") + #""}"#)
    let op: JSONValue = ["op": "insert", "target": ["kind": "root"], "side": "end", "source": ["from": ["kind": "inline", "content": "x"], "as": "markdown"]]
    let ev: JSONValue = ["tool_name": "mcp__claude_ai_Claude_Docs__update", "tool_input": ["ref": ["object": "node", "id": "node1"], "container": ["kind": "project", "id": "doc1"], "payload": ["ops": [op]]]]
    // TS: NaN age never expires, so its docsCallProblem allows this; the pure port says so too…
    #expect(try DocsPolicy.problem(toolName: ev["tool_name"], input: ev["tool_input"], expectation: try JSONParser.parse(try FS.readText(file)), nowMs: NOW) == nil)
    // …but the hook requires a complete DocsExpectation (CONTRACTS §5) before it lets the write through.
    #expect(GuardTest.cli(["docs"], event: ev, env: [DocsExpectation.envVar: file], clock: FakeClock(NOW)).stderr == "docs-guard: 예정된 문서 쓰기가 없습니다.")
  }

  @Test("docs: JS duck typing kept — a null op throws (blocks), a one-char string `ids` behaves like TS")
  func docsDuckTyping() throws {
    let exp: JSONValue = ["docId": "d", "bodyId": "b", "anchorId": "s", "sha": .string(Egress.sha("x")), "createdAt": .number(Double(NOW))]
    func input(_ ops: JSONValue) -> JSONValue { ["ref": ["object": "node", "id": "b"], "container": ["kind": "project", "id": "d"], "payload": ["ops": ops]] }
    #expect(throws: (any Error).self) { try DocsPolicy.problem(toolName: "mcp__claude_ai_Claude_Docs__update", input: input([nil]), expectation: exp, nowMs: NOW) }
    let op: JSONValue = ["op": "insert", "target": ["kind": "blocks", "ids": "s"], "side": "after", "source": ["from": ["kind": "inline", "content": "x"], "as": "markdown"]]
    #expect(try DocsPolicy.problem(toolName: "mcp__claude_ai_Claude_Docs__update", input: input([op]), expectation: exp, nowMs: NOW) == nil, "\"s\".length === 1 && \"s\"[0] === \"s\" in JS")
    #expect(try DocsPolicy.problem(toolName: "mcp__claude_ai_Claude_Docs__update", input: input("{bad"), expectation: exp, nowMs: NOW) == DocsPolicy.Text.oneOp, "ops must be an array")
    #expect(try DocsPolicy.problem(toolName: "mcp__claude_ai_Claude_Docs__update", input: ["ref": ["object": "node", "id": "b"], "container": ["kind": "project", "id": "d"], "payload": "{bad"], expectation: exp, nowMs: NOW) == DocsPolicy.Text.payloadJSON)
    var used = exp.objectValue!
    used["used"] = 1
    #expect(try DocsPolicy.problem(toolName: "mcp__claude_ai_Claude_Docs__update", input: input([op]), expectation: .object(used), nowMs: NOW) == DocsPolicy.Text.noExpectation, "`used: 1` is truthy")
  }

  /// A site expectation file plus the page it points at.
  private struct SiteRig {
    let dir: String
    let expect: String
    let page: String
    let html = "<html>page</html>"
    init(uses: Int? = nil, createdAt: Int = NOW) throws {
      dir = try TempDataRoot.makeTempDir("slackme-site-")
      expect = SiteExpectation.file(stateDir: dir)
      page = JSPath.join(dir, "index.html")
      try FS.writeFile(page, html)
      try FS.writeFile(expect, JSONWriter.stringify(SiteExpectation(slug: "slug-1", path: page, sha: sha256Hex(html), createdAt: Double(createdAt), uses: uses).json), mode: 0o600)
    }
    func run(_ tool: String, _ input: JSONValue, clock: FakeClock = FakeClock(NOW)) -> GuardCLI.Outcome {
      GuardTest.cli(["site", "--data-root", dir, expect], event: ["tool_name": .string("mcp__claude-artifacts__" + tool), "tool_input": input], env: [:], clock: clock)
    }
    func publish(_ extra: [(String, JSONValue)] = []) -> JSONValue {
      .object(JSObject([("slug", "slug-1"), ("files", [["as": "index.html", "path": .string(page)]])] + extra))
    }
    func remove() { FS.rm(dir, recursive: true) }
  }

  @Test("site hook: guide and lookups of the configured artifact pass; one exact publish of the rendered file, at most twice")
  func siteHook() throws {
    let s = try SiteRig()
    defer { s.remove() }
    #expect(s.run("guide", [:]).exitCode == 0)
    #expect(s.run("get_artifact", ["slug": "slug-1"]).exitCode == 0)
    #expect(s.run("list_files", ["slug": "other"]).stderr == "site-guard: 정해진 artifact만 조회할 수 있습니다.")
    #expect(s.run("publish_version", s.publish()).stderr == "site-guard: publish_version 은(는) 허용되지 않습니다.")
    #expect(s.run("publish_files", s.publish([("mode", "replace")])).stderr == "site-guard: 파일 외의 변경(remove/mode/title/icon/contract)은 허용되지 않습니다.")
    #expect(s.run("publish_files", s.publish([("title", "x")])).exitCode == 2)
    #expect(s.run("publish_files", s.publish([("mode", "patch")])).exitCode == 0, "mode patch is the default")
    #expect(try SiteExpectation(json: JSONParser.parse(FS.readText(s.expect)))?.uses == 1)
    #expect(s.run("publish_files", s.publish()).exitCode == 0, "a second try (version conflict)")
    #expect(s.run("publish_files", s.publish()).stderr == "site-guard: 예정된 게시가 없습니다.", "not a third")
  }

  @Test("site hook: other slug, other file, a changed page, a stale expectation, a missing expectation file")
  func siteHookBlocks() throws {
    let s = try SiteRig()
    defer { s.remove() }
    #expect(s.run("publish_files", ["slug": "slug-2", "files": [["as": "index.html", "path": .string(s.page)]]]).stderr == "site-guard: 다른 artifact에는 게시할 수 없습니다.")
    #expect(s.run("publish_files", ["slug": "slug-1", "files": [["as": "index.html", "path": "/etc/hosts"]]]).stderr == "site-guard: 정해진 파일(index.html) 하나만 게시할 수 있습니다.")
    #expect(s.run("publish_files", ["slug": "slug-1", "files": [["as": "other.html", "path": .string(s.page)]]]).exitCode == 2)
    try FS.writeFile(s.page, "<html>changed</html>")
    #expect(s.run("publish_files", s.publish()).stderr == "site-guard: 게시할 파일이 렌더링 이후 바뀌었습니다.")
    let stale = try SiteRig(createdAt: NOW - 16 * 60_000)
    defer { stale.remove() }
    #expect(stale.run("publish_files", stale.publish()).stderr == "site-guard: 예정된 게시가 없습니다.")
    FS.rm(stale.expect)
    let o = stale.run("guide", [:])
    #expect(o.exitCode == 2 && o.stderr == "site-guard: 가드 오류라 막았습니다: ENOENT: no such file or directory, open '\(stale.expect)'", "TS reads the file before anything else")
  }

  @Test("site-result hook: records {at, response}, never blocks, prints nothing")
  func siteResult() throws {
    let dir = try TempDataRoot.makeTempDir("slackme-site-")
    defer { FS.rm(dir, recursive: true) }
    let file = SiteExpectation.resultFile(stateDir: dir)
    #expect(GuardTest.cli(["site-result", "--data-root", dir, file], event: ["tool_response": ["version": "v2"]], env: [:], clock: FakeClock(NOW)) == GuardCLI.Outcome(exitCode: 0))
    #expect(try FS.readText(file) == #"{"at":1768446245678,"response":{"version":"v2"}}"#)
    #expect(GuardTest.cli(["site-result", "--data-root", dir, file], event: [:], env: [:], clock: FakeClock(NOW)) == GuardCLI.Outcome(exitCode: 0))
    #expect(try FS.readText(file) == #"{"at":1768446245678,"response":null}"#)
    FS.rm(file)
    #expect(GuardTest.cli(["site-result", "--data-root", dir, file], "garbage", env: [:]) == GuardCLI.Outcome(exitCode: 0))
    #expect(GuardTest.cli(["site-result", "--data-root", dir, file], "null", env: [:]) == GuardCLI.Outcome(exitCode: 0))
    #expect(!FS.exists(file))
    #expect(GuardTest.cli(["site-result", "--data-root", dir], #"{"tool_response":1}"#, env: [:]) == GuardCLI.Outcome(exitCode: 0), "no file argument")
  }

  @Test("review-bash hook: Bash only, the command checked; anything else blocks")
  func reviewBashHook() {
    #expect(GuardTest.cli(["review-bash"], event: ["tool_name": "Bash", "tool_input": ["command": "git log -1"]], env: [:]).exitCode == 0)
    #expect(GuardTest.cli(["review-bash"], event: ["tool_name": "Bash", "tool_input": ["command": "rm -rf /"]], env: [:]).stderr
      == "review-bash-guard: git 읽기 명령만 허용됩니다 (받은 명령: rm).")
    #expect(GuardTest.cli(["review-bash"], event: ["tool_name": "Read"], env: [:]).stderr == "review-bash-guard: Read 은(는) 이 가드의 대상이 아닙니다.")
    #expect(GuardTest.cli(["review-bash"], event: ["tool_name": "Bash"], env: [:]).stderr == "review-bash-guard: 빈 명령이 있습니다.", "no command → \"\"")
    #expect(GuardTest.cli(["review-bash"], event: ["tool_name": "Bash", "tool_input": nil], env: [:]).stderr == "review-bash-guard: 빈 명령이 있습니다.")
  }

  @Test("parseCommand: words, quotes, joins; refusals keep TS's texts")
  func parseCommand() {
    #expect(ReviewBash.parseCommand(#"git log 'a b' "c\"d" e\ f"#) == .problem(#"셸 문법 "\\" 은(는) 쓸 수 없습니다."#))
    #expect(ReviewBash.parseCommand(#"git log 'a b' "c\"d\\" x||y"#) == .segments([
      .init(argv: ["git", "log", "a b", #"c"d\"#, "x"], after: .start), .init(argv: ["y"], after: .or),
    ]))
    #expect(ReviewBash.parseCommand("a|b&&c;d") == .segments([.init(argv: ["a"], after: .start), .init(argv: ["b"], after: .pipe), .init(argv: ["c"], after: .and), .init(argv: ["d"], after: .semicolon)]))
    #expect(ReviewBash.parseCommand("") == .problem("빈 명령이 있습니다."))
    #expect(ReviewBash.parseCommand("git log |") == .problem("빈 명령이 있습니다."))
    #expect(ReviewBash.parseCommand("git log\nx") == .problem(#"셸 문법 "\n" 은(는) 쓸 수 없습니다."#))
    #expect(ReviewBash.parseCommand("git show 😀:a") == .segments([.init(argv: ["git", "show", "😀:a"], after: .start)]), "astral characters survive the UTF-16 walk")
    #expect(ReviewBash.problem("git") == "허용되지 않은 git 명령입니다: git  (diff/log/show/blame/grep 등 읽기 명령만).")
  }
}
