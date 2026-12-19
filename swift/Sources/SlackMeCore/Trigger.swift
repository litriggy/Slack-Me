// trigger.ts, ported in full by wave 0 (the posted.ts loop-guard tests need it). Owner from wave 1 on: agent C.
// Decides whether a Slack message deserves an answer. Pure except the PostedLog lookups (state/posted.jsonl).
import SlackMeKit

/// A message as the trigger sees it (trigger.ts IncomingMessage).
public struct IncomingMessage: Sendable, Equatable {
  public var channel: String
  /// "channel" | "group" | "im" | "mpim"
  public var channelType: String?
  public var user: String?
  public var botId: String?
  public var subtype: String?
  public var text: String
  public var ts: String
  public var threadTs: String?
  public init(channel: String, channelType: String? = nil, user: String? = nil, botId: String? = nil, subtype: String? = nil, text: String, ts: String, threadTs: String? = nil) {
    self.channel = channel
    self.channelType = channelType
    self.user = user
    self.botId = botId
    self.subtype = subtype
    self.text = text
    self.ts = ts
    self.threadTs = threadTs
  }
}

/// trigger.ts TriggerPolicy.
public struct TriggerPolicy: Sendable, Equatable {
  /// Hard allowlist of channels. Anything else is ignored, mentions included.
  public var channels: [String]
  /// Whose mention we answer (the principal).
  public var approverUserId: String
  public var botUserId: String
  public var questionChannels: [String]
  /// Answer 1:1 DMs sent to the approver. Group DMs (mpim) never.
  public var allowDMs: Bool
  /// "channel:threadTs" of threads the bot replied in recently: replies there continue the conversation.
  public var activeThreads: Set<String>?
  public init(channels: [String], approverUserId: String, botUserId: String, questionChannels: [String], allowDMs: Bool, activeThreads: Set<String>? = nil) {
    self.channels = channels
    self.approverUserId = approverUserId
    self.botUserId = botUserId
    self.questionChannels = questionChannels
    self.allowDMs = allowDMs
    self.activeThreads = activeThreads
  }
}

/// One line of a conversation for ownerAnsweredAfter.
public struct ConversationLine: Sendable, Equatable {
  public var ts: String
  public var user: String
  public var text: String
  public var channel: String?
  public init(ts: String, user: String, text: String, channel: String? = nil) {
    self.ts = ts
    self.user = user
    self.text = text
    self.channel = channel
  }
}

public enum Trigger {
  private static let tags = JSRegex("<[^>]+>", "g")
  private static let questionRe = JSRegex(
    #"[?？]|(나요|까요|가요|인가|있나|없나|되나|하나요|되나요|인가요|일까|ㄴ가요|알려\s*주|궁금|어떻게|왜|언제|어디|누가|무엇|뭐|방법|가능\s*(한가|할까|해요|하나))"#)

  /// 1:1 DM conversation ids start with D (search results carry no channel_type, only the id).
  public static func isDmChannel(_ id: String, type: String? = nil) -> Bool { SlackIds.isDmChannel(id, type: type) }

  /// The old marker only (text alone). The loop guard is PostedLog.isOwnPost, which also knows unmarked posts.
  public static func isBotReply(_ text: String) -> Bool { PostedLog.hasLegacyMarker(text) }

  public static func looksLikeQuestion(_ text: String) -> Bool {
    let stripped = jsTrim(tags.replace(text, with: " "))
    if jsLength(stripped) < 4 { return false }
    return questionRe.test(stripped)
  }

  /// Matches <@U123> and the labelled form <@U123|Name> the Slack MCP returns.
  public static func mentions(_ text: String, _ userId: String) -> Bool { SlackIds.mentions(text, userId) }

  /// Untagged thread replies triggerReason cannot judge alone (it has no thread data):
  /// someone else in a thread the owner is part of → "thread"; the owner right after the bot's own question in a bot
  /// thread → "followup".
  public static func threadReason(
    authorIsOwner: Bool, text: String, ts: String?, channel: String?, ownerInThread: Bool, botActiveInThread: Bool, previousIsBot: Bool,
    posted: PostedLog
  ) -> TriggerReason? {
    let ours = authorIsOwner ? posted.isOwnPost(PostedMessage(text: text, ts: ts, channel: channel)) : PostedLog.hasLegacyMarker(text)
    if ours { return nil }
    if !authorIsOwner { return ownerInThread ? .thread : nil }
    return botActiveInThread && previousIsBot ? .followup : nil
  }

  /// The owner already answered this message himself: a later line of his, in his own words.
  public static func ownerAnsweredAfter(_ conv: [ConversationLine], messageTs: String, ownerId: String, posted: PostedLog) -> Bool {
    conv.contains { x in
      jsNumber(x.ts) > jsNumber(messageTs) && jsStrictEquals(x.user, ownerId)
        && !posted.isOwnPost(PostedMessage(text: x.text, ts: x.ts, channel: x.channel, user: x.user), ownerId: ownerId)
    }
  }

  private static func allowedSubtype(_ s: String?) -> Bool { s == nil || s == "" || s == "thread_broadcast" || s == "file_share" }

  public static func triggerReason(_ m: IncomingMessage, _ p: TriggerPolicy, posted: PostedLog) -> TriggerReason? {
    if m.channelType == "mpim" { return nil }  // group DMs: never
    let dm = isDmChannel(m.channel, type: m.channelType)
    if dm ? !p.allowDMs : !p.channels.contains(where: { jsStrictEquals($0, m.channel) }) { return nil }
    if let b = m.botId, !b.isEmpty { return nil }
    guard let user = m.user, !user.isEmpty, !jsStrictEquals(user, p.botUserId) else { return nil }
    if !allowedSubtype(m.subtype) { return nil }

    let text = m.text
    if mentions(text, p.botUserId) { return .botMention }

    // The bot posts AS the approver: his messages are ignored, except an explicit self-mention outside DMs.
    let asPosted = PostedMessage(text: text, ts: m.ts, channel: m.channel, user: user)
    if jsStrictEquals(user, p.approverUserId) {
      if posted.isBotPost(asPosted, ownerId: p.approverUserId) || dm { return nil }
      return mentions(text, p.approverUserId) ? .mention : nil
    }
    if posted.isBotPost(asPosted, ownerId: p.approverUserId) { return nil }

    // In a 1:1 DM everything is addressed to the approver; the scope gate decides whether to answer.
    if dm { return jsLength(jsTrim(tags.replace(text, with: " "))) >= 2 ? .dm : nil }

    if mentions(text, p.approverUserId) { return .mention }

    let isTopLevel = (m.threadTs ?? "").isEmpty || m.threadTs == m.ts
    if !isTopLevel, let active = p.activeThreads, active.contains("\(m.channel):\(m.threadTs!)") { return .followup }
    if isTopLevel && p.questionChannels.contains(where: { jsStrictEquals($0, m.channel) }) && looksLikeQuestion(text) { return .question }
    return nil
  }
}
