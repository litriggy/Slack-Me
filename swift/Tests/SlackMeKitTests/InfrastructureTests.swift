// ProcessRunner, Log, JsonStore/SeenSet, records, session contracts, stub CLIs, permalinks, paths.
import Foundation
import SlackMeTesting
import Testing

@Suite("process runner")
struct ProcessRunnerTests {
  private let sys = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]

  @Test("exact env (nothing inherited), cwd, stdin bytes; stdout/stderr collected; exit code")
  func basics() async throws {
    let dir = try TempDataRoot.makeTempDir("slackme-proc-")
    defer { FS.rm(dir, recursive: true) }
    let r = try await ProcessRunner.run(ProcessSpec(
      "/bin/sh", ["-c", "env | sort; pwd -P; cat; echo err >&2; exit 3"], environment: ["ONLY": "this", "PATH": "/usr/bin:/bin"], cwd: dir,
      stdin: Array("stdin-bytes\n한국어".utf8)))
    // Only what we passed, plus what sh itself sets (PWD, SHLVL, _, OLDPWD): nothing inherited from this process.
    let shellOwn: Set<String> = ["PWD", "SHLVL", "_", "OLDPWD"]
    let vars = jsSplit(r.stdoutText, "\n").filter { $0.contains("=") }.filter { !shellOwn.contains(String($0.split(separator: "=")[0])) }
    #expect(vars == ["ONLY=this", "PATH=/usr/bin:/bin"], "nothing inherited")
    #expect(r.stdoutText.contains("stdin-bytes\n한국어"))
    #expect(r.stderrText == "err\n")
    #expect(r.exitCode == 3 && r.signal == nil && !r.timedOut)
  }

  @Test("a bare name is looked up on the CHILD's PATH; a missing one fails like Node (spawn x ENOENT)")
  func pathLookup() async throws {
    let stubs = try StubCLI()
    defer { stubs.remove() }
    try stubs.install("claude", responses: [StubResponse(stdout: "{\"result\":\"ok\"}\n", exitCode: 0)])
    let r = try await ProcessRunner.run(ProcessSpec("claude", ["-p", "--model", "x"], environment: ["PATH": stubs.path()], stdin: Array("prompt".utf8)))
    #expect(r.stdoutText == "{\"result\":\"ok\"}\n" && r.exitCode == 0)
    let call = try #require(stubs.calls("claude").first)
    #expect(call.arguments == ["-p", "--model", "x"])
    #expect(call.stdinText == "prompt")
    #expect(call.environment["PATH"] == stubs.path())
    await #expect(throws: ProcessError(code: "ENOENT", message: "spawn nope-cli ENOENT")) {
      _ = try await ProcessRunner.run(ProcessSpec("nope-cli", environment: sys))
    }
  }

  @Test("timeout: SIGTERM at the deadline, SIGKILL after the grace when the child ignores it")
  func timeouts() async throws {
    let soft = try await ProcessRunner.run(ProcessSpec("/bin/sleep", ["30"], environment: sys, timeout: .milliseconds(200)))
    #expect(soft.timedOut && soft.signal == SIGTERM && soft.exitCode == nil)
    let start = ContinuousClock.now
    // The deadline leaves the shell time to set its trap first (a SIGTERM that lands before the trap ends it with
    // SIGTERM instead): under a loaded parallel run 200 ms did not always, and under release/build.sh's nice -n 10 on
    // a busy machine 1 s did not either. The bound only shows the SIGKILL came: without it the loop never ends.
    let hard = try await ProcessRunner.run(ProcessSpec(
      "/bin/sh", ["-c", "trap '' TERM; echo ready; while :; do sleep 0.05; done"], environment: sys, timeout: .seconds(3),
      killGrace: .milliseconds(300)))
    #expect(hard.timedOut && hard.signal == SIGKILL && hard.stdoutText == "ready\n")
    #expect(ContinuousClock.now - start < .seconds(20))
  }

  @Test("an extra descriptor (fd 3) is collected; stdout is capped; the child registry empties")
  func extraFdAndCap() async throws {
    let r = try await ProcessRunner.run(ProcessSpec(
      "/bin/sh", ["-c", "echo reply >&3; head -c 100000 /dev/zero | tr '\\0' x"], environment: sys, stdoutLimit: 1000, extraOutputFDs: [3]))
    #expect(String(decoding: r.extra[3] ?? [], as: UTF8.self) == "reply\n")
    #expect(r.stdout.count == 1000 && r.stdoutTruncated)
    #expect(!ChildRegistry.shared.alive.contains(r.pid))
  }

  @Test("a large stdin is written while the output drains (no pipe deadlock)")
  func bigPipes() async throws {
    let input = [UInt8](repeating: 0x61, count: 3_000_000)
    let r = try await ProcessRunner.run(ProcessSpec("/bin/cat", environment: sys, stdin: input))
    #expect(r.stdout.count == input.count && r.exitCode == 0)
  }

  @Test("start(): a long-running child streams lines both ways (the pack host)")
  func streaming() async throws {
    let p = try ProcessRunner.start(ProcessSpec("/bin/sh", ["-c", "while read l; do echo \"got $l\"; echo \"fd3 $l\" >&3; done"], environment: sys, extraOutputFDs: [3]))
    p.write("one\n")
    p.write("two\n")
    var seen: [String] = []
    for await (fd, line) in p.lines {
      seen.append("\(fd):\(line)")
      if seen.count == 4 { p.closeStdin() }
    }
    let r = await p.wait()
    #expect(Set(seen) == ["1:got one", "1:got two", "3:fd3 one", "3:fd3 two"])
    #expect(r.exitCode == 0)
  }
}

@Suite("kit infrastructure")
struct InfrastructureTests {
  @Test("log line format: ISO [scope] parts joined by spaces")
  func logFormat() {
    #expect(Log.format("posted", ["기록 실패 (C1):", "x"], nowMs: 1_768_446_245_678) == "2026-01-15T03:04:05.678Z [posted] 기록 실패 (C1): x")
  }

  @Test("log line format: a part's line breaks (and the spaces around them) become one space, so one call is one line")
  func logOneLine() {
    let zod = "[\n  {\n    \"code\": \"invalid_format\",\n    \"path\": [\n      \"messages\",\n      43\n    ]\n  }\n]"
    #expect(Log.format("tick", ["실패:", zod], nowMs: 1_768_446_245_678) == #"2026-01-15T03:04:05.678Z [tick] 실패: [ { "code": "invalid_format", "path": [ "messages", 43 ] } ]"#)
    #expect(Log.format("tick", ["a\r\n\r\n  b\t\n", "c"], nowMs: 1_768_446_245_678) == "2026-01-15T03:04:05.678Z [tick] a b c")
  }

  @Test("JsonStore: atomic write as JSON.stringify(v, null, 2), mode 600, fallback on a broken file; SeenSet claims once")
  func stores() throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let s = JsonStore("x.json", dir: root.paths.stateDir) { ["fallback": true] }
    #expect(s.read() == ["fallback": true])
    try s.write(["b": 1, "a": [1, 2]])
    #expect(try FS.readText(s.file) == "{\n  \"b\": 1,\n  \"a\": [\n    1,\n    2\n  ]\n}")
    #expect(try FS.stat(s.file).mode == 0o600)
    try FS.writeFile(s.file, "{broken")
    #expect(s.read() == ["fallback": true])

    let seen = SeenSet(cap: 3, dir: root.paths.stateDir)
    #expect(try seen.claim("a") && !(try seen.claim("a")))
    for k in ["b", "c", "d"] { _ = try seen.claim(k) }
    #expect(try FS.readText(JSPath.join(root.paths.stateDir, "seen.json")) == "[\n  \"b\",\n  \"c\",\n  \"d\"\n]")
    #expect(try SeenSet(cap: 3, dir: root.paths.stateDir).claim("a"), "a fell out of the cap")
  }

  @Test("records keep fields they do not know (TS must read what Swift writes back)")
  func records() throws {
    let raw = try JSONParser.parse(#"{"id":"a1","intent":{"type":"t","x":1},"channel":"C1","threadTs":"1.1","requestMsgTs":"1.2","approvalMsgTs":"","requester":"U1","createdAt":5,"status":"done","result":"r","future":{"k":true}}"#)
    let a = Approval(json: raw)
    #expect(a.status == .done && a.action?.type == "t" && a.extra["future"] == ["k": true])
    #expect(Approval(json: a.json) == a)
    let job = ReviewJob(json: try JSONParser.parse(#"{"id":"j","repo":"o/r","number":7,"requester":"U","channel":"C","threadTs":"1","createdAt":1,"status":"awaiting_approval","attempts":1,"result":{"pr":{"title":"t","url":"u","author":"a","headSha":"abc","base":"main","additions":1,"deletions":2,"isDraft":false,"files":["f"]},"summaryKo":"s","summaryEn":"e","findings":[{"path":"p","line":3,"severity":"minor","titleKo":"t","bodyEn":"b","whyKo":"w","inline":true}],"dropped":[],"approveBlockers":[],"stats":{"agyOk":true,"agyCandidates":0,"codeReviewOk":true,"truncated":false,"minutes":1.5},"reviewedAt":9},"newField":1}"#))
    #expect(job.status == .awaitingApproval && job.result?.findings.first?.severity == .minor && job.extra["newField"] == 1)
    #expect(ReviewJob(json: job.json) == job)
  }

  @Test("session pointer: the jq queue line field for field; seed lines; entries without a transcript and cwd are skipped")
  func sessionPointer() {
    let line = #"{"session_id":"s1","transcript_path":"/t/a.jsonl","cwd":"/w/p","hook_event_name":"PreCompact","reason":null,"trigger":"auto","at":1768446245}"#
    let p = SessionPointer(line: line)
    #expect(p?.sessionId == "s1" && p?.trigger == "auto" && p?.reason == nil && p?.at == 1_768_446_245)
    #expect(p?.queueLine == line)
    let seed = SessionPointer(line: #"{"transcript_path":"/t/b.jsonl","cwd":"/w","hook_event_name":"Seed","at":1}"#)
    #expect(seed?.sessionId == nil && seed?.hookEventName == "Seed")
    #expect(SessionPointer(line: #"{"session_id":"x","transcript_path":"","cwd":"/w"}"#) == nil)
    #expect(SessionPointer(line: "{torn") == nil)
  }

  @Test("session record: caps 20/20/15/10 and 200 UTF-16 units per field; the distill schema carries them")
  func sessionRecord() {
    let long = String(repeating: "가", count: 250)
    var r = SessionRecord(title: long)
    r.decisions = Array(repeating: .init(topic: long, decision: "d", why: "w"), count: 25)
    r.results = Array(repeating: .init(what: "w", evidence: long), count: 21)
    r.process = Array(repeating: "p", count: 16)
    r.open = Array(repeating: "o", count: 11)
    let c = r.capped()
    #expect(c.decisions.count == 20 && c.results.count == 20 && c.process.count == 15 && c.open.count == 10)
    #expect(jsLength(c.title) == 200 && jsLength(c.decisions[0].topic) == 200 && jsLength(c.results[0].evidence) == 200)
    #expect(SessionRecord(json: c.json) == c)
    #expect(SessionRecord.jsonSchema["properties"]?["decisions"]?["maxItems"] == 20)
    #expect(ToolFact(tool: "Edit", path: "a/b.ts", ok: 3, errors: 2).ok == 3)
  }

  @Test("stub CLI records argv, env, cwd and stdin per call and replays responses in order")
  func stubCLI() async throws {
    let stubs = try StubCLI()
    defer { stubs.remove() }
    try stubs.install("agy", responses: [StubResponse(stdout: "first"), StubResponse(stderr: "boom", exitCode: 99)])
    let dir = try TempDataRoot.makeTempDir("slackme-cwd-")
    defer { FS.rm(dir, recursive: true) }
    let env = ["PATH": stubs.path(), "X": "1"]
    let a = try await ProcessRunner.run(ProcessSpec("agy", ["-p", "it's \"quoted\"", ""], environment: env, cwd: dir, stdin: Array("in".utf8)))
    let b = try await ProcessRunner.run(ProcessSpec("agy", [], environment: env))
    let c = try await ProcessRunner.run(ProcessSpec("agy", [], environment: env))
    #expect(a.stdoutText == "first" && b.stderrText == "boom" && b.exitCode == 99 && c.exitCode == 99)
    let calls = stubs.calls("agy")
    #expect(calls.count == 3)
    #expect(calls[0].arguments == ["-p", "it's \"quoted\"", ""] && calls[0].stdinText == "in" && calls[0].environment["X"] == "1")
    #expect(calls[0].cwd == JSPath.resolve([dir], cwd: "/") || calls[0].cwd.hasSuffix(JSPath.basename(dir)))
  }

  @Test("permalinks: message ts, thread ts and channel from a link; the link from its parts")
  func permalinks() {
    let link = "https://x.slack.com/archives/C0FAKE1/p1700000000000100?thread_ts=1699999999.000200&cid=C0FAKE1"
    #expect(Permalink.ts(fromLink: link) == "1700000000.000100")
    #expect(Permalink.ts(fromLink: link, threadTs: "1700000000.000100") == nil)
    #expect(Permalink.threadTs(fromLink: link, ts: "1700000000.000100") == "1699999999.000200")
    #expect(Permalink.channel(fromLink: link) == "C0FAKE1")
    #expect(Permalink.build(teamUrl: "https://x.slack.com/", channel: "C0FAKE1", ts: "1700000000.000100", threadTs: "1699999999.000200") == link)
  }

  @Test("paths: data root from SLACKME_DATA_ROOT (absolute); a test build moves the state dir with SLACKME_TEST_STATE_DIR")
  func paths() throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let p = Paths.resolve(env: ["SLACKME_DATA_ROOT": root.paths.dataRoot, "SLACKME_CODE_ROOT": "/code"], executablePath: "/x/slackme-bot", cwd: "/")
    #expect(p.codeRoot == "/code" && p.dataRoot == root.paths.dataRoot && p.stateDir == JSPath.join(root.paths.dataRoot, "state"))
    #expect(p.configFile == JSPath.join(root.paths.dataRoot, "config", "slackme.json"))
    // Debug (test) builds only: release/build.sh refuses release binaries that carry a SLACKME_TEST_ name.
    #expect(Paths.testStateVariable == "SLACKME_TEST_STATE_DIR")
    let moved = ["SLACKME_DATA_ROOT": root.paths.dataRoot, "SLACKME_CODE_ROOT": "/code", "SLACKME_TEST_STATE_DIR": "/t/state"]
    #expect(Paths.resolve(env: moved, executablePath: "/x/slackme-bot", cwd: "/").stateDir == "/t/state")
    #expect(Paths.testStateDir(["SLACKME_TEST_STATE_DIR": ""]) == nil, "empty = unset")
    #expect(Paths.derivedCodeRoot(executablePath: "/Users/x/slackme/swift/.build/release/slackme-bot") == "/Users/x/slackme")
    #expect(Paths.derivedCodeRoot(executablePath: "/Applications/SlackMe.app/Contents/MacOS/slackme-bot") == "/Applications/SlackMe.app/Contents/Resources/bot")
    #expect(expandHome("~/a/../b", home: "/Users/h") == "/Users/h/b" && expandHome("/abs") == "/abs")
  }

  @Test("BotEnv: .env fills only missing keys (dotenv never overrides); env(name) trims and refuses empty")
  func botEnv() throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    try FS.writeFile(root.paths.envFile, "APPROVER_NAME=FromFile\nPOST_MODE=shadow\nEMPTY=\n")
    let env = BotEnv.load(paths: root.paths, base: ["POST_MODE": "live", "SLACKME_DATA_ROOT": "relative"])
    #expect(env["APPROVER_NAME"] == "FromFile" && env["POST_MODE"] == "live" && env["SLACKME_DATA_ROOT"] == root.paths.dataRoot)
    #expect(throws: BotError("환경변수 EMPTY이(가) 비어 있습니다 (.env 확인)")) { try env.require("EMPTY") }
  }
}

@Suite("contract fakes")
struct ContractFakeTests {
  /// The compile probe for the actor design: @BotActor services and Sendable engines, called from @BotActor code.
  @Test("fakes conform to every contract and are callable from @BotActor") @BotActor
  func fakes() async throws {
    let review: any ReviewService = FakeReviewService()
    let knowledge: any KnowledgeService = FakeKnowledgeService()
    let checks: any GuardSelfCheck = FakeGuardSelfCheck(["send-guard: 종료 코드 0 (기대 2)"])
    let llm = FakeLLM()
    llm.onQuick { r in ModelOutput(text: r.prompt.contains("route") ? #"{"route":"quick","ack":"넵"}"# : "in_scope") }
    let answer: any AnswerEngine = llm
    let quick: any QuickEngine = llm
    let slack = FakeSlack()
    let reader: any SlackReader = slack
    let poster: any SlackPoster = slack
    let pack: any Pack = FakePack()

    let root = try TempDataRoot()
    defer { root.remove() }
    let cfg = try root.config()
    review.start(ReviewHost(cfg: cfg, ownerId: "U0FAKEOWNER", shadow: true, post: { _, _, _ in nil }, reactions: { _, _ in [] }))
    #expect(review.enqueue(ReviewRequest(repo: "example-org/x", number: 7, requester: "U1", channel: "C1", threadTs: "1.1")) != .declined(""))
    #expect(knowledge.voiceSamples(3) == [])
    #expect(await checks.problems().count == 1)
    #expect(try await quick.run(QuickRequest(prompt: "route this", system: "s", model: "haiku")).text.contains("quick"))
    #expect(try await answer.answer(AnswerRequest(prompt: "q", system: "s", model: "sonnet", timeoutSec: 300)).text == "")
    let sealed = try Outbox(stateDir: root.paths.stateDir).seal(channel: "C0FAKECHAN1", threadTs: "1.1", text: "넵")
    let ts = try await poster.post(sealed, verifyOnly: false)
    #expect(try await reader.readThread(channel: "C0FAKECHAN1", threadTs: "1.1").first?.ts == ts)
    #expect(pack.info.actionTypes == ["fake_ping"])
    #expect(llm.calls.count == 2)
  }
}

/// ChildEnvs.bot: the sandbox env with a token or key; in login mode the owner's HOME (the keychain) with the bot's own
/// CLAUDE_CONFIG_DIR, and nothing else of the owner's environment.
@Suite struct BotChildEnvTests {
  @Test("token or API key: exactly the sandbox env; no token: the owner's HOME, the bot's CLAUDE_CONFIG_DIR, no other key")
  func loginModeKeepsTheOwnersHome() throws {
    let dir = try TempDataRoot.makeTempDir("slackme-botenv-")
    defer { FS.rm(dir) }
    let paths = Paths(codeRoot: dir, dataRoot: JSPath.join(dir, "data"))
    let base: [String: String] = ["HOME": "/Users/FAKE", "PATH": "/usr/bin:/bin", "SLACK_USER_TOKEN": "xoxp-FAKE", "USER": "FAKE"]
    for key in ["CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY"] {
      var vars = base
      vars[key] = "FAKE-SECRET-VALUE"
      let env = BotEnv(vars)
      #expect(ChildEnvs.bot(paths: paths, env: env) == ChildEnvs.sandbox(paths: paths, env: env), "\(key)")
    }
    let env = BotEnv(base)
    let e = ChildEnvs.bot(paths: paths, env: env)
    var expected = ChildEnvs.sandbox(paths: paths, env: env)
    expected["HOME"] = "/Users/FAKE"
    #expect(e == expected)
    #expect(e["CLAUDE_CONFIG_DIR"] == JSPath.join(paths.sandboxHome, ".claude"))
    #expect(e["SLACK_USER_TOKEN"] == nil && e["USER"] == nil, "the allowlist still decides what crosses")
  }
}
