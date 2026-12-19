// Wave 2, review H2: hook-dependent runs (review stage B, the Docs writer, the site publisher) start only when the hook
// gate passes (S's HookCanary proves this claude runs --settings hooks) and the boot self-check found nothing, and then
// they start exactly the claude file the gate checked. Refused runs never spawn anything.
import Foundation
@testable import SlackMeCore
import SlackMeGuards
import SlackMeKit
import SlackMeLLM
import SlackMeReview
import SlackMeTesting
import Testing

private struct Fixed: GuardSelfCheck {
  let found: [String]
  func problems() async -> [String] { found }
}

private struct Canary: GuardCanary {
  let why: String?
  func run() async -> String? { why }
}

/// A Sendable counter.
private final class Counter: @unchecked Sendable {
  private let lock = NSLock()
  private var n = 0
  func bump() { lock.withLock { n += 1 } }
  var count: Int { lock.withLock { n } }
}

@Suite("hook gate")
@BotActor
struct HookGateTests {
  @Test("stage B refuses before it starts when the hook check says no, else starts the checked claude; stage C never asks")
  func stageB() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let asked = Counter()
    let env = root.env(["PATH": "/nonexistent-bin"])
    let stages = ReviewStages(
      paths: root.paths, env: env, config: try root.config(), guardBinary: "/nonexistent/slackme-guard", registry: nil,
      hookCheck: {
        asked.bump()
        return HookClearance(problem: "claude 9.9.9: 가드 canary 실패")
      })
    let job = JSPath.join(root.base, "job")
    try FS.mkdirp(job)
    let b = ReviewStageRequest(stage: .codeReview, prompt: "p", system: "", model: "opus", timeout: .seconds(5), jobDir: job)
    do {
      _ = try await stages.run(b)
      Issue.record("stage B ran")
    } catch {
      #expect(jsMessage(error) == "리뷰 B 단계를 시작하지 않음 — 가드 훅을 믿을 수 없음: claude 9.9.9: 가드 canary 실패")
    }
    #expect(asked.count == 1)
    #expect(try stages.spec(b, claude: "/opt/FAKE/claude-2.1.346").executable == "/opt/FAKE/claude-2.1.346", "the checked file")
    #expect(try stages.spec(b).executable == ClaudeCLI.executable(try root.config()))
    let c = ReviewStageRequest(stage: .verify, prompt: "p", system: "s", model: "opus", timeout: .seconds(5), jobDir: job)
    do { _ = try await stages.run(c) } catch { #expect(!jsMessage(error).contains("가드 훅"), "stage C has no hooks: not gated") }
    #expect(asked.count == 1)
  }

  @Test("the Docs writer and the site publisher refuse before they start: nothing spawned, no expectation written")
  func refused() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let stub = try StubCLI()
    defer { stub.remove() }
    try stub.install("claude")
    let env = root.env(["PATH": stub.path(), "APPROVER_USER_ID": "U0FAKEOWNER"])
    var cfg = try root.config()
    let ctx = ReviewContext(
      paths: root.paths, env: env, persona: PersonaContext(cfg: cfg, env: env), guardBinary: "/nonexistent/slackme-guard",
      home: root.base, hookCheck: { HookClearance(problem: "가드 점검 실패: send-guard 전송 차단: 종료 코드 0 (기대 2)") })
    let doc = Config.ReviewDoc(id: "doc-FAKE", bodyId: "body-FAKE", anchorId: nil, url: "https://claude.ai/doc/FAKE")
    do {
      _ = try await DocsWriter(ctx: ctx).addToReviewDoc(doc, markdown: "## x", cfg: cfg)
      Issue.record("the Docs writer ran")
    } catch {
      #expect(jsMessage(error).hasPrefix("문서 쓰기를 시작하지 않음 — 가드 훅을 믿을 수 없음: 가드 점검 실패"))
    }
    cfg.review.site = Config.ReviewSite(slug: "site-FAKE", url: "https://claude.ai/artifact/FAKE-SITE")
    let site = SitePublisher(ctx: ctx, pages: FakeReviewPages(), text: nil)
    do {
      _ = try await site.publish(cfg)
      Issue.record("the site publisher ran")
    } catch {
      #expect(jsMessage(error).hasPrefix("사이트 게시를 시작하지 않음"))
    }
    #expect(stub.calls("claude").isEmpty, "no claude run at all")
    #expect(!FS.exists(DocsExpectation.file(stateDir: root.paths.stateDir)) && !FS.exists(site.expectFile), "no expectation written")
  }

  @Test("cleared: the Docs writer starts exactly the claude file the hook gate checked, not the one on its PATH")
  func checkedFile() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let stub = try StubCLI()
    defer { stub.remove() }
    try stub.install("claude")
    try stub.install("claude-checked", responses: [StubResponse(stdout: #"{"type":"result","is_error":false,"result":"{\"ok\": true}"}"#)])
    let checked = JSPath.join(stub.binDir, "claude-checked")
    let env = root.env(["PATH": stub.path(), "APPROVER_USER_ID": "U0FAKEOWNER"])
    let cfg = try root.config()
    let ctx = ReviewContext(
      paths: root.paths, env: env, persona: PersonaContext(cfg: cfg, env: env), guardBinary: "/nonexistent/slackme-guard",
      home: root.base, hookCheck: { HookClearance(executable: checked) })
    let doc = Config.ReviewDoc(id: "doc-FAKE", bodyId: "body-FAKE", anchorId: nil, url: "https://claude.ai/doc/FAKE")
    _ = try await DocsWriter(ctx: ctx).addToReviewDoc(doc, markdown: "## x", cfg: cfg)
    #expect(stub.calls("claude-checked").count == 1 && stub.calls("claude").isEmpty)
  }

  @Test("the hook check: boot problems refuse; then the gate decides (no canary = refuse, failed = refuse, passed = go)")
  func hookCheck() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    func gate(_ canary: Canary?) -> ClaudeVersionGate {
      ClaudeVersionGate(stateDir: root.paths.stateDir, stateName: HookCanary.stateName, versionText: { "2.1.346 (Claude Code)" }, canary: canary)
    }
    let none = await BotAssembly.hookCheck(gate: gate(nil), boot: nil)()
    #expect(none.problem?.contains("가드 canary를 아직 통과하지 않음") == true)
    let failed = await BotAssembly.hookCheck(gate: gate(Canary(why: "hook did not run")), boot: nil)()
    #expect(failed.problem?.contains("hook did not run") == true)

    let box = BootGuardProblems()
    let check = BotAssembly.hookCheck(gate: gate(Canary(why: nil)), boot: box)
    #expect(await check() == HookClearance(), "self-check not run yet, canary passed")
    #expect(GuardCanaryState(stateDir: root.paths.stateDir, name: HookCanary.stateName).passedVersion == "2.1.346")
    #expect(GuardCanaryState(stateDir: root.paths.stateDir).passedVersion == nil, "the post canary's state is its own")
    _ = await RecordingGuardCheck(inner: Fixed(found: ["send-guard 전송 차단: 종료 코드 0 (기대 2)"]), box: box).problems()
    #expect(await check() == HookClearance(problem: "가드 점검 실패: send-guard 전송 차단: 종료 코드 0 (기대 2)"), "boot problems: reviews off")
  }

  @Test("Kit's builder spells the hook canary's command byte for byte (HookCommand.Sub.verify), and parses it back")
  func verifySub() {
    let bin = "/Applications/Some App.app/Contents/MacOS/slackme-guard"
    let root = "/tmp/x y/state/hook-canary/run-ab'c"
    let s = HookCanary.hookCommand(binary: bin, dataRoot: root, nonce: "abc123")
    #expect(HookCommand.guardCommand(.verify, binary: bin, dataRoot: root, args: ["abc123"]) == s)
    #expect(HookCommand.parse(s) == HookCommand.Parsed(binary: bin, sub: .verify, dataRoot: root, args: ["abc123"]))
  }
}
