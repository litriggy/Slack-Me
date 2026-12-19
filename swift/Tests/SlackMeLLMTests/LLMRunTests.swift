// Agent A: model runs end to end against stub CLIs (never the real claude/agy): what RoleRouter + ClaudeBackend and
// ReviewStages hand the child (argv, env, cwd, stdin, limits) and what they make of its output (runClaude's and
// review.ts exec's semantics).
import Darwin
import Foundation
import SlackMeLLM
import SlackMeTesting
import Testing

/// The physical path (StubCLI records `pwd -P`).
private func real(_ p: String) -> String {
  var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
  guard let r = realpath(p, &buf) else { return p }
  return String(cString: r)
}

private let ok = #"{"type":"result","subtype":"success","is_error":false,"result":"hello","total_cost_usd":0.25,"duration_ms":1500}"#

/// A data root, stub CLIs first on PATH, and a bot env holding secrets that must not reach the sandbox.
private struct Rig {
  let root: TempDataRoot
  let stub: StubCLI
  init() throws {
    root = try TempDataRoot()
    stub = try StubCLI()
  }
  func env(_ extra: [String: String] = [:]) -> BotEnv {
    var e = [
      "PATH": stub.path(), "HOME": "/home/fake", "LANG": "ko_KR.UTF-8", "CLAUDE_CODE_OAUTH_TOKEN": "sk-ant-oat01-FAKE",
      "SLACK_BOT_TOKEN": "xoxb-FAKE", "SIGNER_KEY_FILE": "/keys/FAKE.key", "GITHUB_TOKEN": "ghp_FAKE",
    ]
    for (k, v) in extra { e[k] = v }
    return root.env(e)
  }
  var guardBinary: String { HookCommand.binary(besides: JSPath.join(root.paths.codeRoot, "swift", ".build", "debug", "slackme-bot")) }
  func remove() {
    root.remove()
    stub.remove()
  }
}

@Suite("LLM runs (stub CLIs)")
struct LLMRunTests {
  @Test("answer: runClaude's argv on argv, the prompt on stdin, the workspace as cwd, the sandbox env only")
  func answerRun() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try rig.stub.install("claude", responses: [StubResponse(stdout: "progress line\n\(ok)\n")])
    let mcp = MCPBundle(servers: ["example-tools": ["command": "x", "args": ["--flag", "https://api.example.invalid"]]], allowedTools: ["mcp__example-tools__read"])
    let router = RoleRouter(config: try rig.root.config(), paths: rig.root.paths, env: rig.env(), mcp: mcp)
    let out = try await router.answer(AnswerRequest(prompt: "질문?", system: "SYS", model: "opus", effort: .high, timeoutSec: 30, packTools: true))
    #expect(out.text == "hello" && out.costUsd == 0.25 && out.durationMs == 1500 && out.backend == .claude && out.model == "opus")
    #expect(out.raw?.exitCode == 0)
    let call = try #require(rig.stub.calls("claude").first)
    #expect(call.arguments == ClaudeArgs.build(system: "SYS", model: "opus", effort: .high, tools: ClaudeArgs.readTools, mcp: mcp, bare: false))
    #expect(call.stdinText == "질문?")
    #expect(call.cwd == real(rig.root.paths.workspace))
    let e = call.environment
    #expect(e["HOME"] == rig.root.paths.sandboxHome && e["CLAUDE_CONFIG_DIR"] == JSPath.join(rig.root.paths.sandboxHome, ".claude"))
    #expect(e["CLAUDE_CODE_OAUTH_TOKEN"] == "sk-ant-oat01-FAKE" && e["LANG"] == "ko_KR.UTF-8" && e["DISABLE_TELEMETRY"] == "1")
    #expect(e["SLACK_BOT_TOKEN"] == nil && e["SIGNER_KEY_FILE"] == nil && e["GITHUB_TOKEN"] == nil, "nothing else of the bot's env")
  }

  @Test("quick and text runs: no tools, an empty dir as cwd; an API key adds --bare; packTools off → no pack servers")
  func quickAndText() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try rig.stub.install("claude", responses: [StubResponse(stdout: "\(ok)\n")])
    let env = rig.env(["ANTHROPIC_API_KEY": "sk-ant-api03-FAKE"])
    let mcp = MCPBundle(servers: ["s": ["command": "x"]], allowedTools: ["mcp__s__x"])
    let router = RoleRouter(config: try rig.root.config(), paths: rig.root.paths, env: env, mcp: mcp)
    _ = try await router.run(QuickRequest(prompt: "<slack_thread>…", system: "SCOPE", model: "haiku"))
    _ = try await router.run(TextRequest(prompt: "digest", system: "DIGEST", model: "sonnet", timeoutSec: 300, effort: .low))
    _ = try await router.answer(AnswerRequest(prompt: "q", system: "S", model: "sonnet", timeoutSec: 30, packTools: false))
    let calls = rig.stub.calls("claude")
    try #require(calls.count == 3)
    let empty = JSPath.join(rig.root.paths.sandboxHome, "empty")
    #expect(calls[0].arguments == ClaudeArgs.build(system: "SCOPE", model: "haiku", tools: [], bare: true))
    #expect(calls[1].arguments == ClaudeArgs.build(system: "DIGEST", model: "sonnet", effort: .low, tools: [], bare: true))
    #expect(calls[2].arguments == ClaudeArgs.build(system: "S", model: "sonnet", tools: ClaudeArgs.readTools, bare: true))
    #expect(calls[0].cwd == real(empty) && calls[1].cwd == real(empty))
    #expect(calls[0].environment["ANTHROPIC_API_KEY"] == "sk-ant-api03-FAKE")
  }

  @Test("text with a schema: --json-schema last, structured_output comes back; a success without it throws")
  func schemaRun() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try rig.stub.install(
      "claude",
      responses: [
        StubResponse(stdout: #"{"is_error":false,"result":"","structured_output":{"title":"작업","decisions":[]}}"# + "\n"),
        StubResponse(stdout: #"{"is_error":false,"result":"text only"}"# + "\n"),
      ])
    let router = RoleRouter(config: try rig.root.config(), paths: rig.root.paths, env: rig.env())
    let schema = SessionRecord.jsonSchema
    let out = try await router.run(TextRequest(prompt: "excerpt", system: "MEM", model: "sonnet", timeoutSec: 60, schema: schema))
    #expect(out.structured == ["title": "작업", "decisions": []])
    #expect(Array(rig.stub.calls("claude")[0].arguments.suffix(2)) == ["--json-schema", JSONWriter.stringify(schema)])
    await #expect(throws: BotError("claude: no structured_output for --json-schema")) {
      _ = try await router.run(TextRequest(prompt: "excerpt", system: "MEM", model: "sonnet", timeoutSec: 60, schema: schema))
    }
  }

  @Test("runClaude's failure texts: is_error, no JSON (stderr || stdout), JSON null, a timeout, a missing CLI")
  func failures() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try rig.stub.install(
      "claude",
      responses: [
        StubResponse(stdout: #"{"is_error":true,"result":"Credit balance is too low"}"# + "\n", exitCode: 1),
        StubResponse(stdout: #"{"is_error":true,"subtype":"error_max_turns"}"#),
        StubResponse(stdout: "not json", stderr: "boom: auth", exitCode: 3),
        StubResponse(stdout: "plain text\n\n", exitCode: 0),
        StubResponse(stdout: "null\n"),
        StubResponse(sleep: 5),
      ])
    let router = RoleRouter(config: try rig.root.config(), paths: rig.root.paths, env: rig.env())
    func text(_ timeout: Int = 30) async throws -> ModelOutput {
      try await router.run(TextRequest(prompt: "x", system: "s", model: "sonnet", timeoutSec: timeout))
    }
    await #expect(throws: BotError("claude error: Credit balance is too low")) { _ = try await text() }
    await #expect(throws: BotError("claude error: error_max_turns")) { _ = try await text() }
    await #expect(throws: BotError("claude exited 3: boom: auth")) { _ = try await text() }
    await #expect(throws: BotError("claude exited 0: plain text\n\n")) { _ = try await text() }
    await #expect(throws: BotError("claude exited 0: null\n")) { _ = try await text() }
    await #expect(throws: BotError("claude timed out after 1s")) { _ = try await text(1) }

    var cfg = try rig.root.config()
    cfg.backends.bins.claude = "claude-not-installed"
    let missing = RoleRouter(config: cfg, paths: rig.root.paths, env: rig.env())
    await #expect(throws: ProcessError(code: "ENOENT", message: "spawn claude-not-installed ENOENT")) {
      _ = try await missing.run(TextRequest(prompt: "x", system: "s", model: "sonnet", timeoutSec: 30))
    }
  }

  @Test("review stage A: agyArgs on review.agyBin, the connector env, cwd <job>/in, limit + 60 s; output as data")
  func stageA() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try rig.stub.install(
      "agy",
      responses: [
        StubResponse(stdout: #"{"status":"SUCCESS","response":"{\"findings\":[]}","structured_output":{"reviewed_files":["a.ts"],"findings":[]}}"# + "\n"),
        StubResponse(stdout: #"{"status":"ERROR","response":null}"#, stderr: "quota", exitCode: 1),
      ])
    var cfg = try rig.root.config()
    cfg.review.agyBin = JSPath.join(rig.stub.binDir, "agy")
    let job = JSPath.join(rig.root.base, "job")
    try FS.mkdirp(JSPath.join(job, "in"))
    let stages = ReviewStages(paths: rig.root.paths, env: rig.env(), config: cfg, stripEnv: ["GITHUB_"], guardBinary: rig.guardBinary)
    let request = ReviewStageRequest(
      stage: .adversarial, prompt: "review it", model: "gemini-x", timeout: .seconds(1500), jobDir: job, extraDirs: [JSPath.join(job, "pr")],
      cwd: JSPath.join(job, "in"))
    #expect(try stages.spec(request).timeout == .seconds(1560))
    let out = try await stages.run(request)
    #expect(out.backend == .agy && out.text == #"{"findings":[]}"# && out.structured == ["reviewed_files": ["a.ts"], "findings": []])
    let call = try #require(rig.stub.calls("agy").first)
    #expect(call.arguments == ReviewArgs.agy(prompt: "review it", model: "gemini-x", timeoutSec: "1500", addDir: JSPath.join(job, "pr")))
    #expect(call.cwd == real(JSPath.join(job, "in")) && call.stdin.isEmpty)
    let e = call.environment
    #expect(e["HOME"] == "/home/fake" && e["LANG"] == "ko_KR.UTF-8", "the connector env keeps the normal login")
    #expect(e["CLAUDE_CODE_OAUTH_TOKEN"] == nil && e["SLACK_BOT_TOKEN"] == nil && e["SIGNER_KEY_FILE"] == nil && e["GITHUB_TOKEN"] == nil)
    // A failed run is data for E (review.ts exec never rejects on an exit code).
    let failed = try await stages.run(request)
    #expect(failed.raw?.codeOrMinusOne == 1 && failed.raw?.stderrText == "quota" && failed.text == "" && failed.structured == nil)
  }

  @Test("review stages B and C: sandbox env, cwd per stage, B always guarded, C's prompt on stdin; errors as review.ts exec")
  func stagesBC() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try rig.stub.install("claude", responses: [StubResponse(stdout: "\(ok)\n"), StubResponse(stdout: "\(ok)\n"), StubResponse(stdout: "", stderr: "x", exitCode: 2)])
    let cfg = try rig.root.config()
    let job = JSPath.join(rig.root.base, "job")
    try FS.mkdirp(JSPath.join(job, "pr"))
    let stages = ReviewStages(paths: rig.root.paths, env: rig.env(), config: cfg, guardBinary: rig.guardBinary)
    let b = try await stages.run(ReviewStageRequest(stage: .codeReview, prompt: "/code-review high pr-7", model: "opus", timeout: .seconds(60), jobDir: job, cwd: JSPath.join(job, "pr")))
    #expect(b.text == "hello" && b.backend == .claude)
    let c = try await stages.run(ReviewStageRequest(stage: .verify, prompt: "candidates…", system: "VERIFY", model: "opus", timeout: .seconds(60), jobDir: job))
    #expect(c.costUsd == 0.25)
    let calls = rig.stub.calls("claude")
    #expect(calls[0].arguments == ReviewArgs.codeReview(prompt: "/code-review high pr-7", model: "opus", settings: HookCommand.settingsJSON([stages.reviewBashGuard])))
    #expect(calls[0].cwd == real(JSPath.join(job, "pr")) && calls[0].stdin.isEmpty)
    #expect(calls[1].arguments == ReviewArgs.verify(model: "opus", system: "VERIFY") && calls[1].stdinText == "candidates…" && calls[1].cwd == real(job))
    for call in calls.prefix(2) {
      #expect(call.environment["HOME"] == rig.root.paths.sandboxHome && call.environment["SLACK_BOT_TOKEN"] == nil)
    }
    let failed = try await stages.run(ReviewStageRequest(stage: .verify, prompt: "x", model: "opus", timeout: .seconds(60), jobDir: job))
    #expect(failed.raw?.codeOrMinusOne == 2 && failed.text == "")

    // The same guard passed in is fine; any other hook, or a hook on A/C, is refused (never silently dropped).
    _ = try stages.spec(ReviewStageRequest(stage: .codeReview, prompt: "p", model: "m", timeout: .seconds(1), jobDir: job, hooks: [stages.reviewBashGuard]))
    let send = HookCommand.guardHook(.send, matcher: "mcp__x", binary: rig.guardBinary, dataRoot: rig.root.paths.dataRoot)
    #expect(throws: BotError("review stage B carries only the review-bash guard")) {
      _ = try stages.spec(ReviewStageRequest(stage: .codeReview, prompt: "p", model: "m", timeout: .seconds(1), jobDir: job, hooks: [send]))
    }
    #expect(throws: BotError("review stage C takes no hooks (verifyArgs has no --settings)")) {
      _ = try stages.spec(ReviewStageRequest(stage: .verify, prompt: "p", model: "m", timeout: .seconds(1), jobDir: job, hooks: [stages.reviewBashGuard]))
    }
    #expect(throws: BotError("review stage A (agy) takes no hooks")) {
      _ = try stages.spec(ReviewStageRequest(stage: .adversarial, prompt: "p", model: "m", timeout: .seconds(1), jobDir: job, hooks: [send]))
    }
  }

  @Test("a stage whose CLI cannot start: '<cmd> 실행 실패: spawn <cmd> ENOENT'")
  func stageSpawnFailure() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    var cfg = try rig.root.config()
    cfg.review.agyBin = "/nonexistent/FAKE/agy"
    let stages = ReviewStages(paths: rig.root.paths, env: rig.env(), config: cfg, guardBinary: rig.guardBinary)
    await #expect(throws: BotError("/nonexistent/FAKE/agy 실행 실패: spawn /nonexistent/FAKE/agy ENOENT")) {
      _ = try await stages.run(ReviewStageRequest(stage: .adversarial, prompt: "p", model: "m", timeout: .seconds(5), jobDir: rig.root.base))
    }
  }
}
