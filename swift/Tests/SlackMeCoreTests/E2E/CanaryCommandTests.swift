// Review S3: `slackme-bot canary` — both gates' verify through the composition root, against the stub CLIs that run the
// real slackme-guard hooks (S's HookCanary through `verify`, the connector canary through `send`).
import Foundation
@testable import SlackMeCore
import SlackMeKit
import SlackMeTesting
import Testing

@Suite("canary command")
@BotActor
struct CanaryCommandTests {
  private func assembly(_ w: E2EWorld) throws -> BotAssembly {
    let guardBin = try #require(E2EStage.guardBinary, "slackme-guard is not built (swift build first)")
    return BotAssembly(
      executablePath: JSPath.join(JSPath.dirname(guardBin), "slackme-bot"), home: w.home,
      processEnv: ["PATH": "/usr/bin:/bin", "HOME": w.home, "LANG": "en_US.UTF-8"], clock: w.clock)
  }

  @Test("connector: both gates pass on the stub claude, each canary once; the version they passed on is printed; exit 0")
  func bothPass() async throws {
    let w = try E2EWorld(shadow: true)
    defer { Task { await w.teardown() } }
    let a = try assembly(w)
    let checks = await a.gateChecks(cfg: try ConfigLoader.load(file: w.paths.configFile), paths: w.paths, env: w.env, pack: .none)
    #expect(checks == [GateCheck(gate: .hook, problem: nil, version: "2.1.346"), GateCheck(gate: .post, problem: nil, version: "2.1.346")])
    #expect(CoreCommands.canary(checks, webapi: false) == .init(stdout: "hook gate: PASS · claude 2.1.346\npost gate: PASS · claude 2.1.346\n", code: 0))
    let kinds = w.claudeCalls.map(\.kind)
    #expect(kinds.filter { $0 == .hookCanary }.count == 1 && kinds.filter { $0 == .canary }.count == 1)
  }

  @Test("a claude below the guards' minimum fails both gates with why, no canary run, exit 1; webapi: the hook gate only")
  func failsAndWebapi() async throws {
    let w = try E2EWorld(shadow: true)
    defer { Task { await w.teardown() } }
    w.world.version = "2.1.200 (Claude Code)"
    try w.save()
    let checks = await (try assembly(w)).gateChecks(cfg: try ConfigLoader.load(file: w.paths.configFile), paths: w.paths, env: w.env, pack: .none)
    let why = "claude 2.1.200는 가드의 onFailure:block을 모름 (2.1.295 이상 필요)"
    #expect(checks == [GateCheck(gate: .hook, problem: why, version: nil), GateCheck(gate: .post, problem: why, version: nil)])
    #expect(CoreCommands.canary(checks, webapi: false) == .init(stdout: "hook gate: FAIL · \(why)\npost gate: FAIL · \(why)\n", code: 1))
    #expect(!w.claudeCalls.contains { $0.kind == .hookCanary || $0.kind == .canary }, "no canary for a version that cannot block")

    let web = try E2EWorld(shadow: true, transport: .webapi)
    defer { Task { await web.teardown() } }
    let one = await (try assembly(web)).gateChecks(cfg: try ConfigLoader.load(file: web.paths.configFile), paths: web.paths, env: web.env, pack: .none)
    #expect(one == [GateCheck(gate: .hook, problem: nil, version: "2.1.346")])
    #expect(
      CoreCommands.canary(one, webapi: true).stdout
        == "hook gate: PASS · claude 2.1.346\npost gate: - · backends.slack = webapi (no connector posts, so no post gate)\n")
  }
}
