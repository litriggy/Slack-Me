// The test claude (Support.swift HookingClaude) as a faithful canary model: after canaryEvent() each canary run sends
// exactly what its own prompt asks for, nonce included, so a gate with fresh random nonces passes through the REAL
// send guard, and a claude that sends some other text does not.
import Foundation
import SlackMeGuards
import SlackMeKit
import SlackMeSlack
import SlackMeTesting
import Testing

@Suite("stub canary")
struct StubCanaryTests {
  @Test("canaryEvent(): every run echoes its prompt (random nonces) and passes the real guard; a fixed old text does not")
  func echoes() async throws {
    let bin = try #require(SlackTest.guardBinary)
    let hc = try HookingClaude()
    let r = try ConnectorRig(guardBinary: bin, extraScript: hc.script)
    defer {
      r.remove()
      hc.remove()
    }
    try hc.version("2.1.346 (Claude Code)")
    let canary = ConnectorCanary(setup: r.setup)
    let exe = try #require(canary.resolve())
    try hc.event(channel: ConnectorCanary.channel, threadTs: ConnectorCanary.threadTs, message: ConnectorCanary.text, canary: true)
    #expect(await canary.run(executable: exe) == "send-guard가 실행됐지만 canary 텍스트가 맞지 않음", "the text without this run's nonce")
    try hc.canaryEvent()
    #expect(await canary.run(executable: exe) == nil)
    #expect(await canary.run(executable: exe) == nil, "a second run, a second nonce")
    let prompts = r.calls.filter { $0.arguments.first == "-p" }.map(\.stdinText)
    #expect(prompts.count == 3 && Set(prompts).count == 3, "each run asked for its own text")
  }
}
