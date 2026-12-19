// What the one-off commands need from the composition root (wave 2): the pack's describe for a single run, and D's
// ChannelHistoryReader over B's Slack Web API (the `digest` command; slackio.ts SlackIO with the user token).
import Foundation
import SlackMeKit
import SlackMeKnowledge
import SlackMePack
import SlackMeSlack

extension BotAssembly {
  /// The pack's describe for one command (stripEnv, secretFileEnvs, texts): LocalPack's declaration for this data
  /// root's config (its mcpServers and rex hosts) and wording.json, with no server started (none configured:
  /// PackDescription.none).
  public func packDescribe(_ paths: Paths) async -> PackDescription {
    let env = BotEnv.load(paths: paths, base: processEnv)
    let cfg = try? ConfigLoader.load(file: paths.configFile)
    let rex = RexPack(cfg: cfg, paths: paths, env: env, home: ownerHome(env), botBinary: RexPack.botBinary(besides: executablePath))
    let servers = (cfg?.mcpServers ?? []) + (rex.map { [$0.server] } ?? [])
    let wording = Wording.load(paths)
    if servers.isEmpty && wording == .absent { return .none }
    let tools = ToolLayout.secretKinds(servers: servers, paths: paths, home: ownerHome(env))
    return LocalPack.describe(servers: servers, wording: wording, home: ownerHome(env), env: env, rex: rex, toolSecrets: tools)
  }
}

/// slackio.ts SlackIO for knowledge.ts digestOnce, over the Web API with the owner's user token (TS read with a user
/// token when there was one and wrote nothing; the bot token it also used is gone with the Bolt bot).
public actor WebAPIChannelHistory: ChannelHistoryReader {
  public let api: SlackWebAPI
  /// auth.test url ("https://<workspace>.slack.com/"), for permalinks.
  public nonisolated let teamUrl: String
  private var names: [JSKey: String] = [:]

  public init(api: SlackWebAPI, teamUrl: String) {
    self.api = api
    self.teamUrl = teamUrl
  }

  /// SLACK_USER_TOKEN from the bot's env, the team url from auth.test.
  public static func make(env: BotEnv, session: URLSessionBox = .default) async throws -> WebAPIChannelHistory {
    let token = env.optional("SLACK_USER_TOKEN")
    if !jsStartsWith(token, "xoxp-") { throw BotError("SLACK_USER_TOKEN(xoxp-…)이 없습니다 (.env 확인)") }
    let api = SlackWebAPI(token: token, session: session.session)
    return WebAPIChannelHistory(api: api, teamUrl: try await api.authTest().url)
  }

  /// Top-level messages newer than `oldest`, plus the replies of threads that changed since then, oldest first.
  public func channelSince(_ channel: String, oldest: String) async throws -> [ChannelHistoryMessage] {
    let maxPages = 10
    var top: [JSObject] = []
    var cursor = ""
    for _ in 0..<maxPages {
      var form = [("channel", channel), ("oldest", oldest), ("limit", "200")]
      if !cursor.isEmpty { form.append(("cursor", cursor)) }
      let r = try await api.call("conversations.history", form: form)
      top += (r["messages"]?.arrayValue ?? []).compactMap(\.objectValue)
      cursor = r["response_metadata"]?["next_cursor"]?.stringValue ?? ""
      if cursor.isEmpty { break }
    }
    var all = top
    for m in top {
      let ts = m["ts"]?.stringValue ?? ""
      if jsToNumber(m["reply_count"]) > 0, let latest = m["latest_reply"]?.stringValue, jsCompare(latest, oldest) > 0 {
        let r = try await api.call("conversations.replies", form: [("channel", channel), ("ts", ts), ("oldest", oldest), ("limit", "200")])
        for x in (r["messages"]?.arrayValue ?? []).compactMap(\.objectValue) {
          let xts = x["ts"]?.stringValue ?? ""
          if !jsStrictEquals(xts, ts) && jsCompare(xts, oldest) > 0 { all.append(x) }
        }
      }
    }
    return all.map { m in
      ChannelHistoryMessage(
        ts: m["ts"]?.stringValue ?? "", user: m["user"]?.stringValue ?? "", text: m["text"]?.stringValue, threadTs: m["thread_ts"]?.stringValue,
        botId: m["bot_id"]?.stringValue, subtype: m["subtype"]?.stringValue)
    }.jsSorted { jsCompare($0.ts, $1.ts) < 0 ? -1 : 1 }
  }

  /// display_name || real_name || name || the id ("unknown" without one), cached.
  public func userName(_ user: String) async throws -> String {
    if user.isEmpty { return "unknown" }
    if let hit = names[JSKey(user)] { return hit }
    guard let r = try? await api.call("users.info", form: [("user", user)]), case let .object(u)? = r["user"] else { return user }
    let n = [u["profile"]?["display_name"], u["real_name"], u["name"]].compactMap { $0?.stringValue }.first { !$0.isEmpty } ?? user
    names[JSKey(user)] = n
    return n
  }

  private static let mention = JSRegex("<@([UW][A-Z0-9]+)>", "g")

  /// <@U…> → @name, so the model reads who is addressed.
  public func humanize(_ text: String) async throws -> String {
    var ids: [String] = []
    for m in Self.mention.allMatches(in: text) {
      if let id = m[1], !ids.contains(where: { jsStrictEquals($0, id) }) { ids.append(id) }
    }
    var out = text
    for id in ids { out = jsSplit(out, "<@\(id)>").joined(separator: "@\(try await userName(id))") }
    return out
  }

  public nonisolated func permalink(channel: String, ts: String, threadTs: String?) -> String {
    Permalink.build(teamUrl: teamUrl, channel: channel, ts: ts, threadTs: threadTs)
  }

  /// "#name", else the id.
  public func channelName(_ channel: String) async throws -> String {
    guard let r = try? await api.call("conversations.info", form: [("channel", channel)]), let name = r["channel"]?["name"]?.stringValue, !name.isEmpty
    else { return channel }
    return "#\(name)"
  }
}
