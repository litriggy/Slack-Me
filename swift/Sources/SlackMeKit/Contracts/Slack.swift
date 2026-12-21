// Slack contracts (plan §4): what both transports (claude.ai connector, Web API) return and accept.

/// One Slack message (mcpfetch.ts FetchedMessage). ts/threadTs look like "1700000000.000100"; threadTs is nil for a
/// top-level message (or when it equals ts).
public struct SlackMessage: Sendable, Equatable {
  public var channel: String
  public var ts: String
  public var threadTs: String?
  /// Slack user id ("" when unknown).
  public var user: String
  /// Display name ("" when unknown).
  public var userName: String
  /// Markdown text, mentions kept as <@U…|name> tokens.
  public var text: String
  public var permalink: String

  public init(channel: String, ts: String, threadTs: String? = nil, user: String = "", userName: String = "", text: String, permalink: String = "") {
    self.channel = channel
    self.ts = ts
    self.threadTs = threadTs
    self.user = user
    self.userName = userName
    self.text = text
    self.permalink = permalink
  }
}

/// A reaction on a message: emoji name (may carry "::skin-tone-2") and who reacted.
public struct Reaction: Sendable, Equatable {
  public var name: String
  public var users: [String]
  public init(name: String, users: [String]) {
    self.name = name
    self.users = users
  }
}

/// Why a message is answered (trigger.ts TriggerReason).
public enum TriggerReason: String, Sendable, CaseIterable {
  case mention
  case botMention = "bot-mention"
  case question, dm, followup, thread
}

/// How texts are formatted for a transport (core.ts TextFormat). Both Swift transports use .markdown.
public enum TextFormat: String, Sendable { case mrkdwn, markdown }

/// Reads Slack. Every method is a suspension point (a model run or an HTTP call).
public protocol SlackReader: Sendable {
  var format: TextFormat { get }
  /// New messages (thread replies included) since `after` (YYYY-MM-DD) in `channels`, plus 1:1 DMs to the owner
  /// when `dms`.
  func search(channels: [String], after: String, dms: Bool) async throws -> [SlackMessage]
  func readMessage(channel: String, ts: String) async throws -> SlackMessage?
  func readThread(channel: String, threadTs: String) async throws -> [SlackMessage]
  func readRecent(dm: String, limit: Int) async throws -> [SlackMessage]
  func reactions(channel: String, ts: String) async throws -> [Reaction]
}

/// Posts a sealed text, or adds the sealed reaction. Implementations check it with the send policy right before it
/// leaves.
public protocol SlackPoster: Sendable {
  /// The posted message's ts when the transport returned one (nil: sent without a ts, or verifyOnly).
  func post(_ p: SealedPost, verifyOnly: Bool) async throws -> String?
  /// Adds the reaction (`BotReaction.emoji`) to the message. Throws `PostWithheld`-style errors like `post`.
  func react(_ r: SealedReaction) async throws
}

/// The only reaction the bot adds: 🤖 on a message a deep answer is coming for (the send guard allows no other).
public enum BotReaction {
  public static let emoji = "robot_face"
}

/// Permalink checks both transports share (poster.ts linkToTs, mcpfetch.ts channelFromLink/threadTsFromLink,
/// slackio.ts permalink).
public enum Permalink {
  private static let messageLink = JSRegex(#"\/archives\/[CDG][A-Z0-9]+\/p(\d{10})(\d{6})"#)
  private static let threadParam = JSRegex(#"[?&]thread_ts=(\d+\.\d+)"#)
  private static let channelPart = JSRegex(#"\/archives\/([CDG][A-Z0-9]+)\/"#)

  /// linkToTs: the ts of a real message permalink, unless it is the thread parent (`threadTs`).
  public static func ts(fromLink s: String, threadTs: String? = nil) -> String? {
    guard let m = messageLink.exec(s), let a = m[1], let b = m[2] else { return nil }
    let ts = "\(a).\(b)"
    return ts == threadTs ? nil : ts
  }

  /// threadTsFromLink: thread_ts as Slack encodes it in a reply's permalink; nil for a top-level message.
  public static func threadTs(fromLink link: String, ts: String) -> String? {
    guard let t = threadParam.exec(link)?[1], !t.isEmpty, t != ts else { return nil }
    return t
  }

  /// channelFromLink.
  public static func channel(fromLink link: String) -> String? { channelPart.exec(link)?[1] }

  /// slackio.ts permalink(): `<teamUrl>archives/<channel>/p<ts without the dot>[?thread_ts=…&cid=…]`.
  public static func build(teamUrl: String, channel: String, ts: String, threadTs: String? = nil) -> String {
    let base = "\(teamUrl)archives/\(channel)/p\(jsReplaceFirst(ts, ".", ""))"
    if let t = threadTs, !t.isEmpty, t != ts { return "\(base)?thread_ts=\(t)&cid=\(channel)" }
    return base
  }
}

/// trigger.ts Slack id helpers, one implementation for Core's Trigger and D's knowledge (wave 2).
public enum SlackIds {
  private static let dmId = JSRegex("^D[A-Z0-9]{6,}$")

  /// 1:1 DM conversation ids start with D (search results carry no channel_type, only the id).
  public static func isDmChannel(_ id: String, type: String? = nil) -> Bool { type == "im" || dmId.test(id) }

  /// <@U123> and the labelled <@U123|Name> the Slack MCP returns (the id goes into the pattern unescaped, as in TS).
  public static func mentions(_ text: String, _ userId: String) -> Bool {
    if userId.isEmpty { return false }
    return (try? JSRegex(compiling: "<@\(userId)(\\|[^>]*)?>"))?.test(text) ?? false
  }
}

