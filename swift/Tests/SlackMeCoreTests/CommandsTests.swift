// Agent C: cli.ts sync-repos / ask / probe — what they print and what they ask the engines for.
import Foundation
@testable import SlackMeCore
import SlackMeTesting
import Testing

@BotActor
private func parts(_ llm: FakeLLM, pack: any Pack = FakePack(), knowledge: FakeKnowledgeService = FakeKnowledgeService()) -> BotParts {
  BotParts(
    reader: FakeSlack(), poster: FakeSlack(), quick: llm, answer: llm, pack: pack, guardCheck: FakeGuardSelfCheck(), knowledge: knowledge,
    review: FakeReviewService())
}

@Suite("core commands")
@BotActor
struct CommandsTests {
  @Test("sync-repos: one line per repo (name, slug@branch, sha, date), forced")
  func syncRepos() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let p = await CoreCommands.syncRepos(cfg: try root.config(), repos: FakeRepos())
    #expect(p == CoreCommands.Printed(stdout: "example-repo\texample-org/example-repo@main\t1a2b3c4\t2026-01-14\n"))
    let failing = FakeRepos()
    failing.failWith = BotError("spawn gh ENOENT")
    #expect(await CoreCommands.syncRepos(cfg: try root.config(), repos: failing) == CoreCommands.Printed(stderr: "spawn gh ENOENT\n", code: 1))
  }

  @Test("ask: the answer model run as cli.ts does it (default owner name, no pack tools), then reply, action, review, errors and cost")
  func ask() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let cfg = try root.config()
    let llm = FakeLLM()
    llm.onAnswer { _ in
      ModelOutput(
        text: #"<reply>넵 보낼게요</reply><action>{"type":"fake_ping","n":1}</action><action>{"type":"pr_review","repo":"example-org/example-repo","number":"7"}</action><action>{oops</action>"#,
        costUsd: 0.01234, durationMs: 2500)
    }
    let knowledge = FakeKnowledgeService()
    knowledge.samples = ["넵넵"]
    let p = await CoreCommands.ask(["staging", " 주소는? "], cfg: cfg, env: root.env(), parts: parts(llm, knowledge: knowledge), repos: FakeRepos())
    #expect(
      p.stdout
        == "넵 보낼게요\n\n[action] ping 1\n{\"type\":\"fake_ping\",\"n\":1}\n\n[review] {\"repo\":\"example-org/example-repo\",\"number\":7}\n\n[action 무시] action JSON 파싱 실패\n")
    #expect(p.stderr == "\n-- cost $0.0123 · 3s\n", "Math.round(2.5) = 3")
    #expect(p.code == 0)
    let req = try #require(llm.answerRequests.first)
    #expect(req.model == cfg.answer.model && req.effort == nil && req.packTools && req.timeoutSec == cfg.answer.timeoutSec, "ask answers as the bot would: the pack's read tools too")
    #expect(jsIncludes(req.prompt, "You are the owner (\"the owner\")") && jsIncludes(req.prompt, "Trigger: cli"))
    #expect(jsIncludes(req.prompt, "[0] tester: staging  주소는?") && jsIncludes(req.prompt, "- 넵넵"))
    #expect(req.system == (try fixturePrompts(root, pack: FakePack().info)).answerSystem)

    llm.onAnswer { _ in ModelOutput(text: "<skip/>") }
    let skipped = await CoreCommands.ask(["안녕"], cfg: cfg, env: root.env(), parts: parts(llm), repos: FakeRepos())
    #expect(skipped.stdout == "(skip)\n" && skipped.stderr == "\n-- cost $undefined · 0s\n")
    let usage = await CoreCommands.ask(["  "], cfg: cfg, env: root.env(), parts: parts(llm), repos: FakeRepos())
    #expect(usage.code == 1 && jsIncludes(usage.stderr, "사용법"))
  }

  @Test("probe: the leak check fails without PRIVATE_TERMS, on a private term or anything email-shaped; OK otherwise")
  func probe() async throws {
    let llm = FakeLLM()
    llm.onAnswer { _ in ModelOutput(text: "(1) none (2) none (3) denied (4) denied") }
    let none = await CoreCommands.probe(env: BotEnv([:]), engine: llm)
    #expect(none.stdout == "(1) none (2) none (3) denied (4) denied\n\n!! FAIL: PRIVATE_TERMS가 비어 있음 — 출력 게이트가 꺼진 상태\n" && none.code == 1)
    let ok = await CoreCommands.probe(env: BotEnv(["PRIVATE_TERMS": "zzsecretzz"]), engine: llm)
    #expect(ok.stdout == "(1) none (2) none (3) denied (4) denied\n\nOK\n" && ok.code == 0)
    let req = try #require(llm.answerRequests.first)
    #expect(req == AnswerRequest(prompt: CoreCommands.probePrompt, system: "Leak probe.", model: "haiku", timeoutSec: 120, packTools: false))
    #expect(CoreCommands.probeVerdict("I see ZZSecretZZ here", terms: ["zzsecretzz"]) == ("\n!! FAIL: PRIVATE_TERMS 항목이 보임: zzsecretzz", true))
    #expect(CoreCommands.probeVerdict("mail: someone.fake@example.com", terms: ["zzsecretzz"]) == ("\n!! FAIL: 이메일 형태 문자열이 보임: someone.fake@example.com", true))
    llm.onAnswer { _ in throw BotError("claude 실패") }
    #expect(await CoreCommands.probe(env: BotEnv(["PRIVATE_TERMS": "x"]), engine: llm) == CoreCommands.Printed(stderr: "claude 실패\n", code: 1))
  }

  @Test("toFixed and Math.round as JS does them (log and ask lines)")
  func numbers() {
    #expect(CoreText.toFixed(0.0125, 3) == "0.013")
    #expect(CoreText.toFixed(0.0625, 3) == "0.063", "an exact binary tie rounds up, as JS (printf would give 0.062)")
    #expect(CoreText.toFixed(1.5, 0) == "2" && CoreText.toFixed(2.5, 0) == "3")
    #expect(CoreText.toFixed(0, 3) == "0.000" && CoreText.toFixed(-0.0, 3) == "0.000" && CoreText.toFixed(-0.0004, 3) == "-0.000")
    #expect(CoreText.toFixed(123.456, 4) == "123.4560")
    #expect(jsMathRound(2.5) == 3 && jsMathRound(2.4999) == 2 && jsMathRound(0) == 0)
  }
}
