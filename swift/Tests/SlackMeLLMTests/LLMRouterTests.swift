// Agent A: RoleRouter on RoleEligibility — every role TS runs today is routed under both auth modes; anything not
// allowed, not implemented or missing a guarantee is refused and never run on another backend.
import Foundation
import SlackMeLLM
import SlackMeTesting
import Testing

/// Claude's real capabilities, but it records instead of running.
private final class Recording: LLMBackend, @unchecked Sendable {
  let id: BackendID
  let caps: (@Sendable (AuthMode) -> Capabilities)?
  private let lock = NSLock()
  private var _runs: [Invocation] = []
  var runs: [Invocation] { lock.withLock { _runs } }
  init(_ id: BackendID = .claude, caps: (@Sendable (AuthMode) -> Capabilities)? = nil) {
    self.id = id
    self.caps = caps
  }
  func capabilities(_ auth: AuthMode) -> Capabilities { caps?(auth) ?? ClaudeBackend().capabilities(auth) }
  func run(_ inv: Invocation) async throws -> ModelOutput {
    lock.withLock { _runs.append(inv) }
    return ModelOutput(text: "ok", backend: id, model: inv.model)
  }
}

private final class Stages: ReviewEngine, @unchecked Sendable {
  private let lock = NSLock()
  private var _stages: [ReviewStage] = []
  var stages: [ReviewStage] { lock.withLock { _stages } }
  func run(_ r: ReviewStageRequest) async throws -> ModelOutput {
    lock.withLock { _stages.append(r.stage) }
    return ModelOutput(text: "stage")
  }
}

private func request(_ stage: ReviewStage) -> ReviewStageRequest {
  ReviewStageRequest(stage: stage, prompt: "p", model: "m", timeout: .seconds(60), jobDir: "/tmp/FAKE-job")
}

@Suite("RoleRouter")
struct LLMRouterTests {
  @Test("the default config routes every role TS runs today, under an API key and under an OAuth token")
  func defaultRoutes() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    for auth in [["ANTHROPIC_API_KEY": "sk-ant-api03-FAKE"], ["CLAUDE_CODE_OAUTH_TOKEN": "sk-ant-oat01-FAKE"], [:]] {
      let claude = Recording()
      let stages = Stages()
      let router = RoleRouter(config: try root.config(), paths: root.paths, env: root.env(auth), backends: [.claude: claude], stages: stages)
      _ = try await router.answer(AnswerRequest(prompt: "q", system: "s", model: "opus", timeoutSec: 30))
      _ = try await router.run(QuickRequest(prompt: "q", system: "s", model: "haiku"))
      _ = try await router.quickEngine(for: .scope).run(QuickRequest(prompt: "q", system: "s", model: "haiku"))
      _ = try await router.quickEngine(for: .router).run(QuickRequest(prompt: "q", system: "s", model: "haiku"))
      _ = try await router.run(TextRequest(prompt: "q", system: "s", model: "sonnet", timeoutSec: 60))
      _ = try await router.run(TextRequest(prompt: "q", system: "s", model: "sonnet", timeoutSec: 60, schema: SessionRecord.jsonSchema))
      for s in [ReviewStage.adversarial, .codeReview, .verify] { _ = try await router.run(request(s)) }
      #expect(claude.runs.count == 6)
      #expect(stages.stages == [.adversarial, .codeReview, .verify])
      // The invocations RoleRouter builds: answer reads the workspace, the others run tool-less in an empty dir.
      #expect(claude.runs[0].access == .readOnly(root: root.paths.workspace, scopes: ClaudeArgs.readScopes) && claude.runs[0].cwd == root.paths.workspace)
      #expect(claude.runs.dropFirst().allSatisfy { $0.access == .none && $0.cwd == JSPath.join(root.paths.sandboxHome, "empty") })
      #expect(claude.runs[5].schema == SessionRecord.jsonSchema)
    }
  }

  @Test("skills: only with config answerSkills on, an answer with pack tools asks for them once the workspace has a skill; never by default, never any other run")
  func skills() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let mcp = MCPBundle(servers: ["fake-chain": ["command": "/opt/fake/chain", "args": []]], allowedTools: ["mcp__fake-chain__chain_info"])
    func runs(answerSkills: Bool) async throws -> [Bool] {
      var cfg = try root.config()
      cfg.answerSkills = answerSkills
      let claude = Recording()
      let router = RoleRouter(config: cfg, paths: root.paths, env: root.env(), mcp: mcp, backends: [.claude: claude], stages: Stages())
      _ = try await router.answer(AnswerRequest(prompt: "q", system: "s", model: "opus", timeoutSec: 30))
      _ = try await router.answer(AnswerRequest(prompt: "q", system: "s", model: "opus", timeoutSec: 30, packTools: false))
      _ = try await router.run(QuickRequest(prompt: "q", system: "s", model: "haiku"))
      _ = try await router.quickEngine(for: .scope).run(QuickRequest(prompt: "q", system: "s", model: "haiku"))
      _ = try await router.run(TextRequest(prompt: "q", system: "s", model: "sonnet", timeoutSec: 60))
      #expect(claude.runs[0].mcp == mcp && claude.runs[1].mcp == nil)
      return claude.runs.map(\.skills)
    }
    #expect(try root.config().answerSkills == false, "off by default")
    #expect(try await runs(answerSkills: true) == [false, false, false, false, false], "no skills in the workspace")
    let dir = JSPath.join(root.paths.workspace, ".claude", "skills", "fake-skill")
    try FS.mkdirp(dir)
    try FS.writeFile(JSPath.join(dir, "SKILL.md"), "---\nname: fake-skill\ndescription: invented\n---\n")
    #expect(try await runs(answerSkills: false) == [false, false, false, false, false], "a skill folder alone changes nothing")
    #expect(try await runs(answerSkills: true) == [true, false, false, false, false])
  }

  @Test("a role set to a backend this build does not run is refused, never run on claude")
  func refusesUnimplemented() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    var cfg = try root.config()
    cfg.backends.roles.text = .codex
    cfg.backends.roles.reviewA = .codex
    cfg.backends.roles.scope = .agy
    let claude = Recording()
    let stages = Stages()
    let router = RoleRouter(config: cfg, paths: root.paths, env: root.env(), backends: [.claude: claude], stages: stages)
    await #expect(throws: RoleRefused.self) { _ = try await router.run(TextRequest(prompt: "q", system: "s", model: "m", timeoutSec: 60)) }
    await #expect(throws: RoleRefused.self) { _ = try await router.run(request(.adversarial)) }
    await #expect(throws: RoleRefused.self) { _ = try await router.run(QuickRequest(prompt: "q", system: "s", model: "m")) }
    await #expect(throws: RoleRefused.self) { _ = try await router.quickEngine(for: .scope).run(QuickRequest(prompt: "q", system: "s", model: "m")) }
    _ = try await router.quickEngine(for: .router).run(QuickRequest(prompt: "q", system: "s", model: "m"))
    #expect(claude.runs.count == 1 && stages.stages.isEmpty, "only the router role (still claude) ran")
    do {
      _ = try await router.run(TextRequest(prompt: "q", system: "s", model: "m", timeoutSec: 60))
    } catch let e as RoleRefused {
      #expect(e.role == .text && e.backend == .codex)
      #expect(jsMessage(e) == "text 역할을 codex로 실행하지 않음: 이 빌드에서 허용되지 않음 (가능: claude)")
    }
  }

  @Test("a backend missing a required guarantee is refused (default deny); a schema also needs structured output")
  func refusesMissingCapability() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let weak = Recording(caps: { _ in [.toolless, .promptOffArgv] })
    let router = RoleRouter(config: try root.config(), paths: root.paths, env: root.env(), backends: [.claude: weak])
    _ = try await router.run(TextRequest(prompt: "q", system: "s", model: "m", timeoutSec: 60))
    await #expect(throws: RoleRefused.self) { _ = try await router.run(TextRequest(prompt: "q", system: "s", model: "m", timeoutSec: 60, schema: ["type": "object"])) }
    await #expect(throws: RoleRefused.self) { _ = try await router.answer(AnswerRequest(prompt: "q", system: "s", model: "m", timeoutSec: 30)) }
    #expect(weak.runs.count == 1)
    // No stage runner: every review stage is refused.
    await #expect(throws: RoleRefused.self) { _ = try await router.run(request(.verify)) }
  }

  @Test("claude's capabilities: everything buildClaudeArgs guarantees; no hooks under --bare; none when logged out")
  func claudeCapabilities() {
    let c = ClaudeBackend()
    #expect(c.capabilities(.oauthToken).isSuperset(of: RoleEligibility.required(.answer).union(RoleEligibility.required(.text, schema: true))))
    #expect(c.capabilities(.login).contains(.guardHooks))
    #expect(!c.capabilities(.apiKey).contains(.guardHooks))
    #expect(c.capabilities(.none).isEmpty)
    #expect(ReviewStages.capabilities(.codeReview).isSuperset(of: RoleEligibility.required(.reviewB)), "stage B never passes --bare: hooks run under an API key too")
    #expect(ReviewStages.capabilities(.verify).isSuperset(of: RoleEligibility.required(.reviewVerify)))
    #expect(ReviewStages.capabilities(.adversarial).isSuperset(of: RoleEligibility.required(.reviewA)))
  }
}
