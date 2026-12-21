// The send guard (hooks/send-guard.ts) and the plan §4 exact-match guarantee, shared by both Slack transports:
//   - the connector: `slackme-guard send` runs as the PreToolUse hook of every `claude -p` connector run (matcher
//     mcp__claude_ai_Slack__.*) and applies it to the model's tool call;
//   - the Web API: WebAPIPoster applies `SendPolicy.checkPost` in-process to the exact bytes right before the HTTP call.
// DMs only when trigger.dms; channels only allowlisted, and only as a thread reply; never reply_broadcast or a draft;
// the text must match an unused outbox entry (channel, thread, sha256 of the trimmed text) within 30 minutes, once.
// The one other write is the 🤖 reaction (slack_add_reaction): BotReaction.emoji only, on a message in an allowlisted
// channel (or a DM, with trigger.dms), and only as an unused reaction entry of the outbox, once.
import SlackMeKit

/// A guard's verdict: exit 0 lets the call through, exit 2 blocks it (the reason goes to stderr for the model).
public enum GuardDecision: Sendable, Equatable {
  case allow
  case block(String)

  public var exitCode: Int32 {
    if case .allow = self { return 0 }
    return 2
  }

  public var reason: String? {
    if case let .block(r) = self { return r }
    return nil
  }
}

public enum SendPolicy {
  /// The connector's tool prefix and its only write tool.
  public static let toolPrefix = "mcp__claude_ai_Slack__"
  public static let sendTool = "slack_send_message"
  /// The reaction tool: BotReaction.emoji on a sealed message only (`reactionProblem`, `Outbox.consumeReaction`).
  public static let reactTool = "slack_add_reaction"
  /// Slack reads the connector runs may make (send-guard.ts READS); they pass without a check.
  public static let reads = [
    "slack_search_public_and_private",
    "slack_search_public",
    "slack_read_thread",
    "slack_read_channel",
    "slack_get_reactions",
  ]
  /// Swift only (no TS original): the read-only tool `slackme-bot onboard discover` adds to `reads` (the owner's own
  /// profile). It passes like `reads`; every bot run still names its own tools in --allowedTools, so under dontAsk no
  /// other run can call it.
  public static let onboardingReads = [
    "slack_read_user_profile",
  ]

  private static let prefix = JSRegex("^mcp__claude_ai_Slack__")
  private static let dm = JSRegex("^D[A-Z0-9]{6,}$")
  private static let channelOrGroup = JSRegex("^[CG]")

  /// The guard's texts (send-guard.ts, verbatim).
  public enum Text {
    public static func notInRelay(_ name: String) -> String { "\(name)은(는) relay에서 허용되지 않습니다" }
    public static let dmsOff = "DM 응답이 꺼져 있습니다 (config trigger.dms)"
    public static let notAChannel = "채널(C…/G…) 또는 DM(D…)이 아닌 곳으로는 보내지 않습니다"
    public static func notAllowlisted(_ channel: String) -> String { "허용 목록에 없는 채널입니다: \(channel)" }
    public static let threadOnly = "채널에는 스레드 답글(thread_ts)만 허용됩니다"
    public static let noBroadcast = "reply_broadcast는 허용되지 않습니다"
    public static let noDraft = "draft_id는 허용되지 않습니다"
    public static func verifyMode(match: Bool) -> String { "verify mode (\(match ? "MATCH" : "MISMATCH")) — not sent" }
    public static func notOurReaction(_ emoji: String) -> String { "반응은 \(BotReaction.emoji)만 허용됩니다: \"\(emoji)\"" }
    public static let badMessageTs = "반응을 달 메시지(message_ts)가 올바르지 않습니다"
  }

  /// A 1:1 DM conversation id (a bare U… user id is refused).
  public static func isDM(_ channel: String) -> Bool { dm.test(channel) }

  /// Where a send may go, in send-guard.ts order; nil = allowed. Values are the raw tool-call fields (JS truthiness).
  public static func targetProblem(
    channel: String, threadTs: JSONValue?, replyBroadcast: JSONValue? = nil, draftId: JSONValue? = nil, trigger: Config.Trigger
  ) -> String? {
    if isDM(channel) {
      if !trigger.dms { return Text.dmsOff }
    } else {
      if !channelOrGroup.test(channel) { return Text.notAChannel }
      if !trigger.channels.contains(where: { jsStrictEquals($0, channel) }) { return Text.notAllowlisted(channel) }
      if !jsTruthy(threadTs) { return Text.threadOnly }
    }
    if jsTruthy(replyBroadcast) { return Text.noBroadcast }
    if jsTruthy(draftId) { return Text.noDraft }
    return nil
  }

  /// The whole send-guard decision for one tool call (`ev` = the parsed hook event). Reads pass and other tools are
  /// refused before the config is read (`trigger` is called only for a send, as TS loads the config there). Verify
  /// mode (SEND_GUARD_VERIFY=1) logs MATCH/MISMATCH to state/guard-verify.log, consumes nothing and always blocks.
  /// Otherwise an allowed send consumes its outbox entry. Throws what TS would throw (→ `가드 오류라 막았습니다`).
  public static func decide(
    event ev: JSONValue, trigger: () throws -> Config.Trigger, outbox: Outbox, verify: Bool, verifyLog: String,
    clock: any Clock
  ) throws -> GuardDecision {
    let name = try JSProp.stripPrefix(try JSProp.read(ev, "tool_name"), prefix, expr: "ev.tool_name")
    if (reads + onboardingReads).contains(where: { jsStrictEquals($0, name) }) { return .allow }
    if jsStrictEquals(name, reactTool) {
      return try decideReaction(JSProp.get(ev, "tool_input"), trigger: trigger, outbox: outbox, verify: verify, verifyLog: verifyLog, clock: clock)
    }
    if !jsStrictEquals(name, sendTool) { return .block(Text.notInRelay(name)) }

    let i = JSProp.get(ev, "tool_input")
    let channel = jsToString(JSProp.coalesce(try JSProp.read(i, "channel_id"), ""))
    let t = try trigger()
    if let why = targetProblem(
      channel: channel, threadTs: JSProp.get(i, "thread_ts"), replyBroadcast: JSProp.get(i, "reply_broadcast"),
      draftId: JSProp.get(i, "draft_id"), trigger: t)
    {
      return .block(why)
    }
    let threadTsValue = JSProp.get(i, "thread_ts")
    let threadTs = jsTruthy(threadTsValue) ? jsToString(threadTsValue) : ""
    let message = jsToString(JSProp.coalesce(JSProp.get(i, "message"), ""))
    if verify {
      // Dry verification: report whether the text matched, consume nothing, never let it through.
      let ok = outbox.hasUnused(channel: channel, threadTs: threadTs, text: message)
      try FS.appendFile(verifyLog, "\(jsISOString(clock.nowMs())) \(ok ? "MATCH" : "MISMATCH") len=\(jsLength(message))\n")
      return .block(Text.verifyMode(match: ok))
    }
    if let why = try outbox.consume(channel: channel, threadTs: threadTs, text: message) { return .block(why) }
    return .allow
  }

  /// The reaction's decision: where it goes, then (verify mode: report and block) the single-use outbox entry.
  static func decideReaction(
    _ i: JSONValue?, trigger: () throws -> Config.Trigger, outbox: Outbox, verify: Bool, verifyLog: String, clock: any Clock
  ) throws -> GuardDecision {
    let channel = jsToString(JSProp.coalesce(try JSProp.read(i, "channel_id"), ""))
    let ts = jsToString(JSProp.coalesce(JSProp.get(i, "message_ts"), ""))
    let emoji = jsToString(JSProp.coalesce(JSProp.get(i, "emoji"), ""))
    if let why = reactionProblem(channel: channel, ts: ts, emoji: emoji, trigger: try trigger()) { return .block(why) }
    if verify {
      let ok = outbox.hasUnusedReaction(channel: channel, ts: ts, emoji: emoji)
      try FS.appendFile(verifyLog, "\(jsISOString(clock.nowMs())) \(ok ? "MATCH" : "MISMATCH") reaction\n")
      return .block(Text.verifyMode(match: ok))
    }
    if let why = try outbox.consumeReaction(channel: channel, ts: ts, emoji: emoji) { return .block(why) }
    return .allow
  }

  /// Where a reaction may go; nil = allowed: BotReaction.emoji only, on a message (a Slack ts) in an allowlisted channel
  /// or, with trigger.dms, a DM. Unlike a send, no thread is needed: it goes on the message itself.
  public static func reactionProblem(channel: String, ts: String, emoji: String, trigger: Config.Trigger) -> String? {
    if !jsStrictEquals(emoji, BotReaction.emoji) { return Text.notOurReaction(emoji) }
    if isDM(channel) {
      if !trigger.dms { return Text.dmsOff }
    } else {
      if !channelOrGroup.test(channel) { return Text.notAChannel }
      if !trigger.channels.contains(where: { jsStrictEquals($0, channel) }) { return Text.notAllowlisted(channel) }
    }
    if !slackTs.test(ts) { return Text.badMessageTs }
    return nil
  }
  private static let slackTs = JSRegex(#"^\d{10}\.\d{6}$"#)

  /// The Web API poster's in-process check of the reaction it is about to add: the same rules, then the outbox entry.
  public static func checkReaction(_ r: SealedReaction, trigger: Config.Trigger, outbox: Outbox) throws -> String? {
    if let why = reactionProblem(channel: r.channel, ts: r.ts, emoji: r.emoji, trigger: trigger) { return why }
    return try outbox.consumeReaction(channel: r.channel, ts: r.ts, emoji: r.emoji)
  }

  /// The Web API poster's in-process check of the exact text it is about to send (no broadcast or draft is ever
  /// requested there): the same target rules, then the single-use outbox match. nil = send it now.
  public static func checkPost(_ p: SealedPost, trigger: Config.Trigger, outbox: Outbox) throws -> String? {
    let thread: JSONValue? = p.threadTs.isEmpty ? nil : .string(p.threadTs)
    if let why = targetProblem(channel: p.channel, threadTs: thread, trigger: trigger) { return why }
    return try outbox.consume(channel: p.channel, threadTs: p.threadTs, text: p.text)
  }
}
