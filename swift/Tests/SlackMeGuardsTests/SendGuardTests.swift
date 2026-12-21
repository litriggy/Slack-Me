// The send guard (hooks/send-guard.ts → `slackme-guard send`), ported from test/core.test.ts plus the TS semantics
// the port has to keep (JS truthiness and String(), the order of checks, verify mode, fail-closed errors).
import Foundation
import SlackMeGuards
import SlackMeTesting
import Testing

private let NOW = 1_768_446_245_678

/// A temp data root (fixture config: channels C0FAKECHAN1/2, dms true) and helpers to run the guard against it.
private struct SendRig {
  let root: TempDataRoot
  let clock = FakeClock(NOW)
  init() throws { root = try TempDataRoot() }
  var env: [String: String] { root.env().vars }
  var outbox: Outbox { Outbox(stateDir: root.paths.stateDir, clock: clock) }
  @discardableResult
  func seal(_ channel: String, _ threadTs: String, _ text: String) throws -> SealedPost { try outbox.seal(channel: channel, threadTs: threadTs, text: text) }
  func run(_ event: JSONValue, env extra: [String: String] = [:]) -> GuardCLI.Outcome {
    GuardTest.cli(["send", "--data-root", root.paths.dataRoot], event: event, env: env.merging(extra) { $1 }, clock: clock)
  }
  func runRaw(_ stdin: String) -> GuardCLI.Outcome {
    GuardTest.cli(["send", "--data-root", root.paths.dataRoot], stdin, env: env, clock: clock)
  }
  func writeConfig(_ json: String) throws { try FS.writeFile(root.paths.configFile, json) }
  func remove() { root.remove() }
}

private func blocked(_ o: GuardCLI.Outcome, _ reason: String) -> Bool { o.exitCode == 2 && o.stderr == "send-guard: \(reason)" }

@Suite("send guard")
struct SendGuardTests {
  // TS: send-guard: only exact outbox text, allowlisted channel, in-thread
  @Test("send-guard: only exact outbox text, allowlisted channel, in-thread")
  func exactOutboxText() async throws {
    let bin = try #require(GuardTest.binary, "slackme-guard must be built next to the tests")
    let root = try TempDataRoot()
    defer { root.remove() }
    let cfg = try root.config()  // the test data root: the hook reads the same file
    let ch = try #require(cfg.trigger.channels.first)
    #expect(cfg.trigger.dms, "the test config allowlists a channel and DMs")
    // Exactly the command Claude Code runs (HookCommand): quoted absolute paths, fail closed.
    let command = HookCommand.guardCommand(.send, binary: bin, dataRoot: root.paths.dataRoot)
    let env = root.env().vars
    func run(_ event: JSONValue) async throws -> GuardTest.Run { try await GuardTest.sh(command, event: event, env: env) }
    let outbox = Outbox(stateDir: root.paths.stateDir)
    let text = "guard-test \(jsDateNow())"
    _ = try outbox.seal(channel: ch, threadTs: "111.222", text: text)
    let altered = try await run(GuardTest.send(["channel_id": .string(ch), "thread_ts": "111.222", "message": .string(text + " (edited)")]))
    #expect(altered.code == 2 && altered.stderr == "send-guard: \(Outbox.notInOutbox)", "altered text")
    let other = try await run(GuardTest.send(["channel_id": "C0FAKEOTHR1", "thread_ts": "111.222", "message": .string(text)]))
    #expect(other.code == 2 && other.stderr == "send-guard: 허용 목록에 없는 채널입니다: C0FAKEOTHR1", "other channel")
    let noThread = try await run(GuardTest.send(["channel_id": .string(ch), "message": .string(text)]))
    #expect(noThread.code == 2 && noThread.stderr == "send-guard: 채널에는 스레드 답글(thread_ts)만 허용됩니다", "not in thread")
    let user = try await run(GuardTest.send(["channel_id": "U0FAKEUSER1", "thread_ts": "111.222", "message": .string(text)]))
    #expect(user.code == 2 && user.stderr == "send-guard: 채널(C…/G…) 또는 DM(D…)이 아닌 곳으로는 보내지 않습니다", "a user id is not a DM")
    let exact = try await run(GuardTest.send(["channel_id": .string(ch), "thread_ts": "111.222", "message": .string(text)]))
    #expect(exact.code == 0 && exact.stderr.isEmpty && exact.stdout.isEmpty, "exact match passes")
    let again = try await run(GuardTest.send(["channel_id": .string(ch), "thread_ts": "111.222", "message": .string(text)]))
    #expect(again.code == 2 && again.stderr == "send-guard: \(Outbox.notInOutbox)", "single use")
    // The 🤖: robot_face only, on a message in an allowlisted channel, only as a sealed reaction entry, once.
    let msg = "1700000100.000100"
    func react(_ channel: String, _ ts: String, _ emoji: String) async throws -> GuardTest.Run {
      try await run(GuardTest.slack("slack_add_reaction", ["channel_id": .string(channel), "message_ts": .string(ts), "emoji": .string(emoji)]))
    }
    let unsealed = try await react(ch, msg, "robot_face")
    #expect(unsealed.code == 2 && unsealed.stderr == "send-guard: \(Outbox.reactionNotInOutbox)", "nothing sealed")
    _ = try outbox.seal(channel: ch, threadTs: msg, text: text)
    #expect(try await react(ch, msg, "robot_face").stderr == "send-guard: \(Outbox.reactionNotInOutbox)", "a post's entry never allows a reaction")
    _ = try outbox.sealReaction(channel: ch, ts: msg, emoji: "robot_face")
    let wrongEmoji = try await react(ch, msg, "thumbsup")
    #expect(wrongEmoji.code == 2 && wrongEmoji.stderr == #"send-guard: 반응은 robot_face만 허용됩니다: "thumbsup""#, "another emoji")
    let otherChannel = try await react("C0FAKEOTHR1", msg, "robot_face")
    #expect(otherChannel.code == 2 && otherChannel.stderr == "send-guard: 허용 목록에 없는 채널입니다: C0FAKEOTHR1", "other channel")
    let badTs = try await react(ch, "111.222", "robot_face")
    #expect(badTs.code == 2 && badTs.stderr == "send-guard: 반응을 달 메시지(message_ts)가 올바르지 않습니다", "not a message ts")
    let sealedReaction = try await run(GuardTest.send(["channel_id": .string(ch), "thread_ts": .string(msg), "message": .string(text + "x")]))
    #expect(sealedReaction.code == 2, "a reaction's entry never allows a post")
    let reacted = try await react(ch, msg, "robot_face")
    #expect(reacted.code == 0 && reacted.stderr.isEmpty && reacted.stdout.isEmpty, "the sealed reaction passes")
    #expect(try await react(ch, msg, "robot_face").code == 2, "single use")
    #expect(!outbox.hasUnusedReaction(channel: ch, ts: msg, emoji: "robot_face"))
    // DMs (config trigger.dms = true): top-level reply allowed, still exact-match + single use
    let dmText = "dm-guard-test \(jsDateNow())"
    _ = try outbox.seal(channel: "D0FAKEDM123", threadTs: "", text: dmText)
    #expect(try await run(GuardTest.send(["channel_id": "D0FAKEDM123", "message": .string(dmText + "!")])).code == 2, "DM altered text")
    #expect(try await run(GuardTest.send(["channel_id": "D0FAKEDM123", "message": .string(dmText)])).code == 0, "DM exact top-level passes")
    #expect(try await run(GuardTest.send(["channel_id": "D0FAKEDM123", "message": .string(dmText)])).code == 2, "DM single use")
    #expect(try await run(GuardTest.slack("slack_read_thread")).code == 0, "reads pass")
  }

  @Test("every read tool passes; reads never load the config (a broken config still lets reads through)")
  func readsPass() throws {
    let r = try SendRig()
    defer { r.remove() }
    try r.writeConfig("{broken")
    for t in SendPolicy.reads { #expect(r.run(GuardTest.slack(t)) == GuardCLI.Outcome(exitCode: 0), "\(t)") }
    // A bare tool name (no prefix) is a read too: TS strips the prefix only when present.
    #expect(r.run(["tool_name": "slack_read_channel", "tool_input": [:]]).exitCode == 0)
    // Any other Slack tool is refused before the config is read.
    #expect(blocked(r.run(GuardTest.slack("slack_send_message_draft")), "slack_send_message_draft은(는) relay에서 허용되지 않습니다"))
    #expect(blocked(r.run(["tool_name": "mcp__other__slack_send_message", "tool_input": [:]]), "mcp__other__slack_send_message은(는) relay에서 허용되지 않습니다"))
    // A send with a broken config fails closed with the config's own error.
    let o = r.run(GuardTest.send(["channel_id": "C0FAKECHAN1", "thread_ts": "1.2", "message": "x"]))
    #expect(o.exitCode == 2 && o.stderr.hasPrefix("send-guard: 가드 오류라 막았습니다: "))
  }

  @Test("onboarding: the owner's profile read passes like the other reads; every other Slack tool stays blocked")
  func onboardingReadPasses() throws {
    let r = try SendRig()
    defer { r.remove() }
    FS.rm(r.root.paths.configFile)  // `onboard discover` runs before any config exists
    #expect(SendPolicy.onboardingReads == ["slack_read_user_profile"])
    for t in SendPolicy.onboardingReads { #expect(r.run(GuardTest.slack(t)) == GuardCLI.Outcome(exitCode: 0), "\(t)") }
    for t in [
      "slack_list_user_channels", "slack_send_message_draft", "slack_schedule_message", "slack_create_canvas",
      "slack_update_canvas", "slack_create_list", "slack_add_list_record", "slack_update_list_record", "slack_create_conversation",
      "slack_get_file_upload_url", "slack_complete_file_upload",
    ] {
      #expect(blocked(r.run(GuardTest.slack(t)), "\(t)은(는) relay에서 허용되지 않습니다"), "\(t)")
    }
    let send = r.run(GuardTest.send(["channel_id": "C0FAKECHAN1", "thread_ts": "1.2", "message": "x"]))
    #expect(send.exitCode == 2 && send.stderr.hasPrefix("send-guard: 가드 오류라 막았습니다: "), "no config: a send fails closed")
    let react = r.run(GuardTest.slack("slack_add_reaction", ["channel_id": "C0FAKECHAN1", "message_ts": "1700000100.000100", "emoji": "robot_face"]))
    #expect(react.exitCode == 2 && react.stderr.hasPrefix("send-guard: 가드 오류라 막았습니다: "), "no config: a reaction fails closed")
  }

  @Test("malformed events fail closed with V8's messages")
  func malformedEvents() throws {
    let r = try SendRig()
    defer { r.remove() }
    #expect(blocked(r.runRaw(""), "가드 오류라 막았습니다: Unexpected end of JSON input"))
    #expect(blocked(r.runRaw("null"), "가드 오류라 막았습니다: Cannot read properties of null (reading 'tool_name')"))
    #expect(blocked(r.runRaw("5"), "가드 오류라 막았습니다: Cannot read properties of undefined (reading 'replace')"))
    #expect(blocked(r.runRaw("{}"), "가드 오류라 막았습니다: Cannot read properties of undefined (reading 'replace')"))
    #expect(blocked(r.runRaw(#"{"tool_name":null}"#), "가드 오류라 막았습니다: Cannot read properties of null (reading 'replace')"))
    #expect(blocked(r.runRaw(#"{"tool_name":7}"#), "가드 오류라 막았습니다: ev.tool_name.replace is not a function"))
    #expect(blocked(r.runRaw(#"{"tool_name":"mcp__claude_ai_Slack__slack_send_message"}"#), "가드 오류라 막았습니다: Cannot read properties of undefined (reading 'channel_id')"))
    #expect(blocked(r.runRaw(#"{"tool_name":"mcp__claude_ai_Slack__slack_send_message","tool_input":null}"#), "가드 오류라 막았습니다: Cannot read properties of null (reading 'channel_id')"))
    // tool_input of another type has no channel_id: String(undefined ?? "") = "" → not a channel.
    #expect(blocked(r.runRaw(#"{"tool_name":"mcp__claude_ai_Slack__slack_send_message","tool_input":"C0FAKECHAN1"}"#), SendPolicy.Text.notAChannel))
  }

  @Test("JS truthiness and String() of the tool fields, as TS reads them")
  func truthiness() throws {
    let r = try SendRig()
    defer { r.remove() }
    try r.seal("C0FAKECHAN1", "111.222", "hello")
    let base: [(String, JSONValue)] = [("channel_id", "C0FAKECHAN1"), ("message", "hello")]
    func with(_ extra: [(String, JSONValue)]) -> JSONValue { GuardTest.send(.object(JSObject(base + extra))) }
    #expect(blocked(r.run(with([("thread_ts", "")])), SendPolicy.Text.threadOnly))
    #expect(blocked(r.run(with([("thread_ts", 0)])), SendPolicy.Text.threadOnly))
    #expect(blocked(r.run(with([("thread_ts", "111.222"), ("reply_broadcast", "false")])), SendPolicy.Text.noBroadcast), "a non-empty string is truthy")
    #expect(blocked(r.run(with([("thread_ts", "111.222"), ("draft_id", "d1")])), SendPolicy.Text.noDraft))
    #expect(blocked(r.run(with([("thread_ts", "111.222"), ("reply_broadcast", true), ("draft_id", "d1")])), SendPolicy.Text.noBroadcast), "broadcast is checked first")
    // A numeric thread_ts is String()-ed: 111.222 → "111.222" matches the entry (TS does the same).
    #expect(r.run(with([("thread_ts", 111.222), ("reply_broadcast", false), ("draft_id", "")])).exitCode == 0)
    // The outbox digest trims: surrounding whitespace still matches (single use, so seal again).
    try r.seal("C0FAKECHAN1", "111.222", "hello")
    #expect(r.run(GuardTest.send(["channel_id": "C0FAKECHAN1", "thread_ts": "111.222", "message": "  hello \n"])).exitCode == 0)
    // An empty message is "" (undefined ?? ""), never a match for real text.
    try r.seal("C0FAKECHAN1", "111.222", "hello")
    #expect(blocked(r.run(GuardTest.send(["channel_id": "C0FAKECHAN1", "thread_ts": "111.222"])), Outbox.notInOutbox))
  }

  @Test("channel rules: DMs need trigger.dms; G… channels allowlisted; a lookalike id is not the allowlisted one")
  func channelRules() throws {
    let r = try SendRig()
    defer { r.remove() }
    try r.writeConfig(#"{"trigger":{"channels":["C0FAKECHAN1","G0FAKEGRP01"],"dms":false}}"#)
    try r.seal("D0FAKEDM123", "", "dm")
    #expect(blocked(r.run(GuardTest.send(["channel_id": "D0FAKEDM123", "message": "dm"])), SendPolicy.Text.dmsOff))
    #expect(blocked(r.run(GuardTest.send(["channel_id": "D0FAKE", "message": "dm"])), SendPolicy.Text.notAChannel), "D + 5 chars is not a DM id")
    try r.seal("G0FAKEGRP01", "1.2", "group")
    #expect(r.run(GuardTest.send(["channel_id": "G0FAKEGRP01", "thread_ts": "1.2", "message": "group"])).exitCode == 0)
    // U+212A KELVIN SIGN is canonically equivalent to "K": Swift's == would call these equal, JS (and the guard) not.
    try r.seal("C0FAKECHAN1", "1.2", "k")
    let lookalike = "C0FA\u{212A}ECHAN1"
    #expect(blocked(r.run(GuardTest.send(["channel_id": .string(lookalike), "thread_ts": "1.2", "message": "k"])), SendPolicy.Text.notAllowlisted(lookalike)))
  }

  @Test("outbox: expiry after 30 minutes, other thread, nothing consumed on a block")
  func outboxRules() throws {
    let r = try SendRig()
    defer { r.remove() }
    try r.seal("C0FAKECHAN1", "1.2", "old")
    r.clock.advance(30 * 60_000)
    #expect(blocked(r.run(GuardTest.send(["channel_id": "C0FAKECHAN1", "thread_ts": "1.2", "message": "old"])), Outbox.notInOutbox), "expired")
    try r.seal("C0FAKECHAN1", "1.2", "fresh")
    r.clock.advance(29 * 60_000)
    #expect(blocked(r.run(GuardTest.send(["channel_id": "C0FAKECHAN1", "thread_ts": "1.3", "message": "fresh"])), Outbox.notInOutbox), "other thread")
    #expect(r.run(GuardTest.send(["channel_id": "C0FAKECHAN1", "thread_ts": "1.2", "message": "fresh"])).exitCode == 0, "still unused after a block")
  }

  @Test("verify mode (SEND_GUARD_VERIFY=1, env or the data root's .env): logs MATCH/MISMATCH, consumes nothing, always blocks")
  func verifyMode() throws {
    let r = try SendRig()
    defer { r.remove() }
    try r.seal("C0FAKECHAN1", "1.2", "check me")
    let ev = GuardTest.send(["channel_id": "C0FAKECHAN1", "thread_ts": "1.2", "message": "check me"])
    #expect(blocked(r.run(ev, env: ["SEND_GUARD_VERIFY": "1"]), "verify mode (MATCH) — not sent"))
    #expect(blocked(r.run(GuardTest.send(["channel_id": "C0FAKECHAN1", "thread_ts": "1.2", "message": "other"]), env: ["SEND_GUARD_VERIFY": "1"]), "verify mode (MISMATCH) — not sent"))
    // Policy problems still come first (TS order).
    #expect(blocked(r.run(GuardTest.send(["channel_id": "C0FAKECHAN1", "message": "check me"]), env: ["SEND_GUARD_VERIFY": "1"]), SendPolicy.Text.threadOnly))
    let log = try FS.readText(r.root.paths.state("guard-verify.log"))
    #expect(log == "2026-01-15T03:04:05.678Z MATCH len=8\n2026-01-15T03:04:05.678Z MISMATCH len=5\n")
    // From the data root's .env too (config.ts loads it in TS).
    try FS.writeFile(r.root.paths.envFile, "SEND_GUARD_VERIFY=1\n")
    #expect(blocked(r.run(ev), "verify mode (MATCH) — not sent"))
    FS.rm(r.root.paths.envFile)
    #expect(r.run(ev).exitCode == 0, "nothing was consumed in verify mode")
    // dotenv never overrides the process env: SEND_GUARD_VERIFY=true there beats the .env's 1 ("true" is not "1").
    try r.seal("C0FAKECHAN1", "1.2", "check me")
    try FS.writeFile(r.root.paths.envFile, "SEND_GUARD_VERIFY=1\n")
    #expect(r.run(ev, env: ["SEND_GUARD_VERIFY": "true"]).exitCode == 0)
  }

  @Test("a missing or broken config blocks every send with the config's error")
  func configErrors() throws {
    let r = try SendRig()
    defer { r.remove() }
    let file = r.root.paths.configFile
    FS.rm(file)
    let ev = GuardTest.send(["channel_id": "C0FAKECHAN1", "thread_ts": "1.2", "message": "x"])
    #expect(blocked(r.run(ev), "가드 오류라 막았습니다: ENOENT: no such file or directory, open '\(file)'"))
    try r.writeConfig(#"{"trigger":{"channels":["bad id"]}}"#)
    let o = r.run(ev)
    #expect(o.exitCode == 2 && jsIncludes(o.stderr, "invalid_format"), "zod issues")
  }

  @Test("SendPolicy.checkPost: the Web API's in-process check of the exact sealed bytes")
  func checkPost() throws {
    let r = try SendRig()
    defer { r.remove() }
    let trigger = try r.root.config().trigger
    let p = try r.seal("C0FAKECHAN1", "1.2", "exact")
    #expect(try SendPolicy.checkPost(p, trigger: trigger, outbox: r.outbox) == nil)
    #expect(try SendPolicy.checkPost(p, trigger: trigger, outbox: r.outbox) == Outbox.notInOutbox, "once")
    let top = try r.seal("C0FAKECHAN1", "", "top-level in a channel")
    #expect(try SendPolicy.checkPost(top, trigger: trigger, outbox: r.outbox) == SendPolicy.Text.threadOnly)
    let dm = try r.seal("D0FAKEDM123", "", "dm")
    #expect(try SendPolicy.checkPost(dm, trigger: trigger, outbox: r.outbox) == nil)
    let user = try r.seal("U0FAKEUSER1", "", "to a user id")
    #expect(try SendPolicy.checkPost(user, trigger: trigger, outbox: r.outbox) == SendPolicy.Text.notAChannel)
  }

  @Test("unknown subcommands and no subcommand fail closed")
  func unknownSub() {
    #expect(GuardTest.cli(["bogus"], "{}", env: [:]).exitCode == 2)
    #expect(GuardTest.cli([], "{}", env: [:]).exitCode == 2)
  }
}
