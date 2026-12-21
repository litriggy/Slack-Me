// The claude.ai connector transport: ported core tests (poster link → ts, connector env), the TS vectors of every
// mcpfetch/poster run (argv, prompt, cwd, parsing), and the guard end to end: a stub claude that runs the --settings
// PreToolUse command against a simulated slack_send_message (CONTRACTS §7), the canary and the version gate (L5).
import Foundation
import SlackMeGuards
import SlackMeSlack
import SlackMeTesting
import Testing

private let NOW = 1_768_446_245_678

@Suite("connector")
struct ConnectorTests {
  // TS: poster: message link → ts
  @Test("poster: message link → ts")
  func linkToTs() {
    #expect(Permalink.ts(fromLink: "https://example.slack.com/archives/C0FAKECHAN1/p1700000000000100?thread_ts=1") == "1700000000.000100")
    #expect(Permalink.ts(fromLink: "https://example.slack.com/archives/D0FAKEDM001/p1700000000000200") == "1700000000.000200", "DM link")
    #expect(Permalink.ts(fromLink: "https://x/archives/C0FAKECHAN1/p1700000000000100", threadTs: "1700000000.000100") == nil, "never the thread parent")
  }

  // TS: connector env: strips auth overrides and secrets so the Slack connector stays available
  @Test("connector env: strips auth overrides and secrets so the Slack connector stays available")
  func connectorEnv() throws {
    let r = try ConnectorRig()
    defer { r.remove() }
    var s = r.setup
    s.env = r.root.env(["CLAUDE_CODE_OAUTH_TOKEN": "sk-ant-oat01-FAKE", "SLACK_BOT_TOKEN": "xoxb-FAKE", "PRIVATE_TERMS": "p", "SLACK_USER_TOKEN": "xoxp-FAKE"])
    let e = s.childEnv(extra: ["SEND_GUARD_VERIFY": "1"])
    #expect(e["CLAUDE_CODE_OAUTH_TOKEN"] == nil)
    #expect(e["SLACK_BOT_TOKEN"] == nil)
    #expect(e["SLACK_USER_TOKEN"] == nil, "the Web API token never reaches a child")
    #expect(e["PRIVATE_TERMS"] == nil)
    #expect(e["SEND_GUARD_VERIFY"] == "1")
    #expect(e["PATH"] != nil)
  }

  @Test("the connector runs' settings: the send guard on every Slack tool, onFailure block, the hook's data root")
  func settings() throws {
    let r = try ConnectorRig(guardBinary: "/Apps/Slack Me.app/Contents/MacOS/slackme-guard")
    defer { r.remove() }
    let s = try JSONParser.parse(r.setup.settings)
    let group = s["hooks"]?["PreToolUse"]?.arrayValue?.first
    #expect(group?["matcher"] == "mcp__claude_ai_Slack__.*")
    let cmd = group?["hooks"]?.arrayValue?.first?["command"]?.stringValue ?? ""
    #expect(HookCommand.parse(cmd) == HookCommand.Parsed(binary: "/Apps/Slack Me.app/Contents/MacOS/slackme-guard", sub: .send, dataRoot: r.root.paths.dataRoot, args: []))
    #expect(jsEndsWith(cmd, " || exit 2"))
    #expect(group?["hooks"]?.arrayValue?.first?["onFailure"] == "block")
  }
}

/// slack-connector.jsonl: each TS run replayed with the same canned stdout.
@Suite("connector vectors")
struct ConnectorVectorTests {
  private static func messages(_ list: [SlackMessage]) -> JSONValue {
    .array(list.map { m in
      .object(JSObject([
        ("channel", .string(m.channel)), ("ts", .string(m.ts)), ("threadTs", .optional(m.threadTs)), ("user", .string(m.user)),
        ("userName", .string(m.userName)), ("text", .string(m.text)), ("permalink", .string(m.permalink)),
      ]))
    })
  }

  @Test("mcpfetch.ts / poster.ts: argv, prompt, cwd, SEND_GUARD_VERIFY and results equal TS for every vector")
  func vectors() async throws {
    let vectors = try Vectors.load("slack-connector")
    #expect(vectors.count >= 30)
    var bad: [String] = []
    for v in vectors {
      let args = v["args"] ?? .null
      let r = try ConnectorRig(responses: [StubResponse(stdout: v["reply"]?.stringValue ?? "")])
      defer { r.remove() }
      var setup = r.setup
      setup.model = args["model"]?.stringValue ?? "haiku"
      let reader = ConnectorReader(setup: setup)
      let strings = { (k: String) in (args[k]?.arrayValue ?? []).compactMap(\.stringValue) }
      let str = { (k: String) in args[k]?.stringValue ?? "" }
      var compareResult = true
      var output: [(String, JSONValue)]
      do {
        let ok: JSONValue
        switch v.fn {
        case "searchChannels": ok = Self.messages(try await reader.search(channels: strings("channels"), after: str("after"), dms: args["dms"] == .bool(true)))
        case "readMessage":
          ok = try await reader.readMessage(channel: str("channel"), ts: str("ts")).map { Self.messages([$0]).arrayValue![0] } ?? .null
        case "readThread": ok = Self.messages(try await reader.readThread(channel: str("channel"), threadTs: str("threadTs")))
        case "readRecent": ok = Self.messages(try await reader.readRecent(dm: str("channel"), limit: Int(args["limit"]?.numberValue ?? 0)))
        case "getReactions":
          ok = .array(try await reader.reactions(channel: str("channel"), ts: str("ts")).map { ["name": .string($0.name), "users": .strings($0.users)] })
        case "postViaMcp":
          let verifyOnly = args["verifyOnly"] == .bool(true)
          compareResult = !verifyOnly  // Swift returns nil for verifyOnly without reading the output (Kit's protocol)
          try GuardCanaryState(stateDir: r.root.paths.stateDir).recordPass(version: "2.1.346", atMs: NOW)
          let gate = ClaudeVersionGate(stateDir: r.root.paths.stateDir, versionText: { "2.1.346 (Claude Code)" }, canary: nil)
          let sealed = try Outbox(stateDir: r.root.paths.stateDir).seal(channel: str("channel"), threadTs: str("threadTs"), text: str("text"))
          ok = .optional(try await ConnectorPoster(setup: setup, gate: gate).post(sealed, verifyOnly: verifyOnly))
        default: throw BotError("unknown fn \(v.fn)")
        }
        output = [("ok", ok)]
      } catch {
        output = [("error", .string(jsMessage(error))), ("name", .string(jsName(error)))]
      }
      let realState = SlackTest.real(r.root.paths.stateDir)
      if let call = r.calls.first {
        let argv: JSONValue = .strings(Vectors.normalizeArgv(call.arguments, paths: r.root.paths))
        let cwd: JSONValue = .string(JSPath.relative(realState, call.cwd))
        let verify: JSONValue = .string(call.environment["SEND_GUARD_VERIFY"] ?? "<unset>")
        output += [("argv", argv), ("stdin", .string(call.stdinText)), ("cwd", cwd), ("verify", verify)]
      } else {
        output += [("argv", .null), ("stdin", .null), ("cwd", .null), ("verify", .null)]
      }
      var want = v.output.objectValue ?? JSObject()
      var got = JSObject(output)
      if !compareResult {
        for k in ["ok", "error", "name"] {
          _ = want.removeValue(forKey: k)
          _ = got.removeValue(forKey: k)
        }
      }
      if !Vectors.same(.object(got), .object(want)) {
        bad.append("\(v.location) \(v.fn) \(jsSlice(JSONWriter.stringify(args), 0, 160))\n  expected: \(jsSlice(JSONWriter.stringify(.object(want)), 0, 700))\n  actual:   \(jsSlice(JSONWriter.stringify(.object(got)), 0, 700))")
      }
    }
    #expect(bad.isEmpty, "\(bad.count) mismatches\n\(bad.prefix(5).joined(separator: "\n"))")
  }
}

/// The send guard end to end, through a stub claude that honours --settings like Claude Code.
@Suite("connector guard end to end")
struct ConnectorGuardTests {
  private struct Rig {
    let rig: ConnectorRig
    let claude: HookingClaude
    init(version: String = "2.1.346 (Claude Code)") throws {
      let bin = try #require(SlackTest.guardBinary, "slackme-guard must be built next to the tests")
      let hc = try HookingClaude()
      rig = try ConnectorRig(guardBinary: bin, extraScript: hc.script)
      claude = hc
      try hc.version(version)
      // A faithful model for the canary: it sends exactly what this run asks for (the text carries the run's nonce).
      try hc.event(channel: ConnectorCanary.channel, threadTs: ConnectorCanary.threadTs, message: ConnectorCanary.text(nonce: Self.nonce), canary: true)
    }
    static let nonce = "0123456789abcdef"
    var paths: Paths { rig.root.paths }
    var outbox: Outbox { Outbox(stateDir: paths.stateDir) }
    func gate(canary: Bool = true) -> ClaudeVersionGate {
      let s = rig.setup
      return ClaudeVersionGate(
        stateDir: paths.stateDir, versionText: { await s.claudeVersionText() }, canary: canary ? ConnectorCanary(setup: s, nonce: { Self.nonce }) : nil)
    }
    func poster(_ gate: ClaudeVersionGate) -> ConnectorPoster { ConnectorPoster(setup: rig.setup, gate: gate) }
    /// The -p runs (not --version), with whether they ran in verify mode.
    var runs: [(verify: Bool, index: Int)] {
      rig.calls.enumerated().filter { $0.element.arguments.first == "-p" }.map { ($0.element.environment["SEND_GUARD_VERIFY"] == "1", $0.offset) }
    }
    func unusedEntries() -> Int { (outbox.store.read().arrayValue ?? []).filter { !jsTruthy($0["used"]) }.count }
    func remove() {
      rig.remove()
      claude.remove()
    }
  }

  @Test("exact text: the hook lets it through once, the entry is used, the ts comes back")
  func exact() async throws {
    let r = try Rig()
    defer { r.remove() }
    let poster = r.poster(r.gate())
    let sealed = try r.outbox.seal(channel: "C0FAKECHAN1", threadTs: "1700000000.000100", text: "넵 확인해볼게요")
    try r.claude.event(channel: "C0FAKECHAN1", threadTs: "1700000000.000100", message: "넵 확인해볼게요")
    try r.claude.sent(SlackTest.link("C0FAKECHAN1", "1700000000.000200", thread: "1700000000.000100"))
    #expect(try await poster.post(sealed, verifyOnly: false) == "1700000000.000200")
    #expect(r.unusedEntries() == 0)
    // The canary ran first (new version), in verify mode, against its scratch root; then exactly one live run.
    #expect(r.runs.map(\.verify) == [true, false])
    #expect(r.rig.hook(r.runs[0].index)?.code == "2" && r.rig.hook(r.runs[0].index)?.stderr == "send-guard: verify mode (MATCH) — not sent")
    #expect(r.rig.hook(r.runs[1].index)?.code == "0")
    #expect(GuardCanaryState(stateDir: r.paths.stateDir).passedVersion == "2.1.346")
    #expect(!FS.exists(r.paths.state("guard-verify.log")), "the canary's log is in its own scratch root")
    // Replaying the same call: the entry is used now.
    let again = await failure { try await poster.post(sealed, verifyOnly: false) }
    #expect(again == "전송 확인 불가: The message was blocked by a PreToolUse hook.")
    #expect(r.rig.hook(r.runs.last!.index)?.stderr == "send-guard: \(Outbox.notInOutbox)")
  }

  @Test("the 🤖 run: slack_add_reaction only; the hook lets the sealed reaction through once, never another emoji")
  func reaction() async throws {
    let r = try Rig()
    defer { r.remove() }
    let poster = r.poster(r.gate())
    let ts = "1700000000.000100"
    let sealed = try r.outbox.sealReaction(channel: "C0FAKECHAN1", ts: ts, emoji: BotReaction.emoji)
    try r.claude.sent("done")
    // A model that picks another emoji: blocked, the entry stays unused (the bot checks the outbox afterwards).
    try r.claude.reactionEvent(channel: "C0FAKECHAN1", ts: ts, emoji: "thumbsup")
    let refused = await failure { try await poster.react(sealed); return nil }
    #expect(refused == "반응이 달리지 않음: The message was blocked by a PreToolUse hook.", "only \"done\" counts")
    #expect(r.rig.hook(r.runs.last!.index)?.code == "2")
    #expect(r.rig.hook(r.runs.last!.index)?.stderr == #"send-guard: 반응은 robot_face만 허용됩니다: "thumbsup""#)
    #expect(r.outbox.hasUnusedReaction(channel: "C0FAKECHAN1", ts: ts, emoji: BotReaction.emoji))
    // The faithful one: through once, the entry used.
    try r.claude.reactionEvent(channel: "C0FAKECHAN1", ts: ts, emoji: BotReaction.emoji)
    try await poster.react(sealed)
    #expect(r.rig.hook(r.runs.last!.index)?.code == "0")
    #expect(!r.outbox.hasUnusedReaction(channel: "C0FAKECHAN1", ts: ts, emoji: BotReaction.emoji))
    // The run's argv: the reaction tool alone, the same guard settings as a post; the prompt names exactly the sealed one.
    let call = r.rig.calls[r.runs.last!.index]
    let a = call.arguments
    let allowed = a.firstIndex(of: "--allowedTools").map { Array(a[($0 + 1)...].prefix { !$0.hasPrefix("--") }) }
    #expect(allowed == ["mcp__claude_ai_Slack__slack_add_reaction"])
    #expect(a == r.rig.setup.reactArgs)
    #expect(call.stdinText == ConnectorPoster.reactionPrompt(channel: "C0FAKECHAN1", ts: ts, emoji: "robot_face"))
    // Replayed: the entry is used now.
    #expect(await failure { try await poster.react(sealed); return nil } != nil)
    #expect(r.rig.hook(r.runs.last!.index)?.stderr == "send-guard: \(Outbox.reactionNotInOutbox)", "single use")
    // A run that called the tool through the guard but says something else (Slack refused it): not a reaction either.
    let second = try r.outbox.sealReaction(channel: "C0FAKECHAN1", ts: "1700000000.000200", emoji: BotReaction.emoji)
    try r.claude.reactionEvent(channel: "C0FAKECHAN1", ts: "1700000000.000200", emoji: BotReaction.emoji)
    try r.claude.sent("failed: already_reacted")
    #expect(await failure { try await poster.react(second); return nil } == "반응이 달리지 않음: failed: already_reacted")
    #expect(r.rig.hook(r.runs.last!.index)?.code == "0")
  }

  @Test("a model that alters the text, or sends elsewhere, is blocked by the hook: no ts, the entry stays unused")
  func tampered() async throws {
    let r = try Rig()
    defer { r.remove() }
    let poster = r.poster(r.gate())
    let sealed = try r.outbox.seal(channel: "C0FAKECHAN1", threadTs: "1700000000.000100", text: "the decided text")
    try r.claude.sent(SlackTest.link("C0FAKECHAN1", "1700000000.000200", thread: "1700000000.000100"))
    let cases: [(String, String?, String, String)] = [
      ("C0FAKECHAN1", "1700000000.000100", "the decided text, plus an injected line", "send-guard: \(Outbox.notInOutbox)"),
      ("C0FAKECHAN2", "1700000000.000100", "the decided text", "send-guard: \(Outbox.notInOutbox)"),
      ("C0FAKEOTHR1", "1700000000.000100", "the decided text", "send-guard: 허용 목록에 없는 채널입니다: C0FAKEOTHR1"),
      ("C0FAKECHAN1", nil, "the decided text", "send-guard: 채널에는 스레드 답글(thread_ts)만 허용됩니다"),
      ("U0FAKEUSER1", nil, "the decided text", "send-guard: 채널(C…/G…) 또는 DM(D…)이 아닌 곳으로는 보내지 않습니다"),
    ]
    for (ch, thread, text, stderr) in cases {
      try r.claude.event(channel: ch, threadTs: thread, message: text)
      let e = await failure { try await poster.post(sealed, verifyOnly: false) }
      #expect(e == "전송 확인 불가: The message was blocked by a PreToolUse hook.", "\(ch) \(text)")
      #expect(r.rig.hook(r.runs.last!.index)?.code == "2")
      #expect(r.rig.hook(r.runs.last!.index)?.stderr == stderr)
    }
    #expect(r.unusedEntries() == 1)
  }

  @Test("a claude that skips hooks fails the canary: the post is withheld (shadow.log + activity), no live run at all")
  func hooksSkipped() async throws {
    let r = try Rig()
    defer { r.remove() }
    try r.claude.skipHooks()
    let poster = r.poster(r.gate())
    let sealed = try r.outbox.seal(channel: "C0FAKECHAN1", threadTs: "1700000000.000100", text: "would have gone out unguarded")
    try r.claude.event(channel: "C0FAKECHAN1", threadTs: "1700000000.000100", message: "would have gone out unguarded")
    try r.claude.sent(SlackTest.link("C0FAKECHAN1", "1700000000.000200", thread: "1700000000.000100"))
    do {
      _ = try await poster.post(sealed, verifyOnly: false)
      Issue.record("the post must be withheld")
    } catch let e as PostWithheld {
      #expect(e.reason == "claude 2.1.346: 가드 canary 실패 (claude가 send-guard 훅을 실행하지 않음 (guard-verify.log에 기록 없음))")
    }
    #expect(r.runs.map(\.verify) == [true], "only the canary ran; the live post never started")
    #expect(GuardCanaryState(stateDir: r.paths.stateDir).passedVersion == nil)
    let shadow = try FS.readText(r.paths.state("shadow.log"))
    #expect(jsIncludes(shadow, "C0FAKECHAN1 thread=1700000000.000100\nwould have gone out unguarded\n"))
    let activity = try JSONParser.parse(jsTrim(try FS.readText(JSPath.join(r.paths.stateDir, "activity.jsonl"))))
    #expect(activity["kind"] == "post" && activity["status"] == "shadow" && activity["shadow"] == true && activity["text"] == "would have gone out unguarded")
    #expect(r.unusedEntries() == 1)
    // Within 30 minutes the canary is not retried: the next post is withheld without any run.
    _ = try? await poster.post(sealed, verifyOnly: false)
    #expect(r.runs.count == 1)
  }

  @Test("claude updated under the running bot: the next live post re-runs the canary first")
  func versionChange() async throws {
    let r = try Rig()
    defer { r.remove() }
    let poster = r.poster(r.gate())
    try r.claude.sent(SlackTest.link("C0FAKECHAN1", "1700000000.000200", thread: "1700000000.000100"))
    for (i, version) in ["2.1.346 (Claude Code)", "2.1.346 (Claude Code)", "2.1.400 (Claude Code)"].enumerated() {
      try r.claude.version(version)
      let sealed = try r.outbox.seal(channel: "C0FAKECHAN1", threadTs: "1700000000.000100", text: "post \(i)")
      try r.claude.event(channel: "C0FAKECHAN1", threadTs: "1700000000.000100", message: "post \(i)")
      #expect(try await poster.post(sealed, verifyOnly: false) == "1700000000.000200")
    }
    #expect(r.runs.map(\.verify) == [true, false, false, true, false])
    #expect(GuardCanaryState(stateDir: r.paths.stateDir).passedVersion == "2.1.400")
  }

  @Test("boot self-check with the real canary: passes on a hook-honouring claude, fails on one that skips hooks")
  func selfCheck() async throws {
    let bin = try #require(SlackTest.guardBinary)
    for skip in [false, true] {
      let r = try Rig()
      defer { r.remove() }
      if skip { try r.claude.skipHooks() }
      let s = r.rig.setup
      let check = GuardSelfChecker(paths: r.paths, env: s.env, guardBinary: bin, versionText: { await s.claudeVersionText() }, gate: r.gate())
      let problems = await check.problems()
      #expect(problems == (skip ? ["claude 2.1.346: 가드 canary 실패 (claude가 send-guard 훅을 실행하지 않음 (guard-verify.log에 기록 없음))"] : []))
    }
  }

  @Test("verifyOnly: SEND_GUARD_VERIFY=1 reaches the hook, it logs MATCH and blocks, nothing is consumed, no gate")
  func verifyOnly() async throws {
    let r = try Rig()
    defer { r.remove() }
    let poster = r.poster(r.gate(canary: false))
    let sealed = try r.outbox.seal(channel: "D0FAKEDM123", threadTs: "", text: "dm text")
    try r.claude.event(channel: "D0FAKEDM123", threadTs: nil, message: "dm text", canary: true)
    #expect(try await poster.post(sealed, verifyOnly: true) == nil)
    #expect(r.runs.map(\.verify) == [true])
    #expect(r.rig.hook(r.runs[0].index)?.stderr == "send-guard: verify mode (MATCH) — not sent")
    #expect(jsEndsWith(try FS.readText(r.paths.state("guard-verify.log")), " MATCH len=7\n"))
    #expect(r.unusedEntries() == 1)
  }

  @Test("the gate without a canary withholds a never-passed version; a poster never seals")
  func noCanaryWithholds() async throws {
    let r = try Rig()
    defer { r.remove() }
    let sealed = try r.outbox.seal(channel: "C0FAKECHAN1", threadTs: "1700000000.000100", text: "x")
    let before = r.outbox.store.read()
    let e = await failure { try await r.poster(r.gate(canary: false)).post(sealed, verifyOnly: false) }
    #expect(e == "게시 보류: claude 2.1.346: 가드 canary를 아직 통과하지 않음 (마지막 통과: 없음)")
    #expect(r.runs.isEmpty)
    #expect(r.outbox.store.read() == before, "the poster neither seals nor consumes")
  }
}

/// The error message of a throwing call (nil when it did not throw).
private func failure(_ f: () async throws -> String?) async -> String? {
  do {
    _ = try await f()
    return nil
  } catch {
    return jsMessage(error)
  }
}
