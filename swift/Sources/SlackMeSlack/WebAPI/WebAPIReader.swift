// Slack Web API reader (plan §4 (b), written fresh): the same queries and permalink checks as the connector, so Core
// sees the same SlackMessage shapes whichever transport runs:
//   search / searchOwner  search.messages (search:read) with mcpfetch.ts's queries (in:<#C…>, to:me, from:<@U…>);
//                         channel only from the permalink, ts must match its permalink, thread_ts from the permalink
//                         (not conversations.history: it misses replies under old parents). Matches are read newest
//                         first (as TS's connector search asked), at most 5 pages of 100, and handed back oldest
//                         first: a channel busier than that still gives its newest messages.
//   readMessage           conversations.history at exactly ts (inclusive) — the top-level message
//   readThread            conversations.replies (parent first), every message's threadTs = the thread
//   readRecent            conversations.history of a 1:1 DM, oldest first
//   reactions             reactions.get full=true
// Texts get `<@U…>` mentions rewritten to the connector's `<@U…|name>` form; names come from a users.info cache.
import SlackMeGuards
import SlackMeKit

/// users.info names and auth.test, cached for the process (names never expire; a failed lookup is not cached).
public actor SlackDirectory {
  private let api: SlackWebAPI
  private var names: [JSKey: String] = [:]
  private var auth: SlackWebAPI.Auth?

  public init(api: SlackWebAPI) { self.api = api }

  /// slackio.ts userName: display_name || real_name || name || the id itself.
  public func name(_ id: String) async -> String {
    if id.isEmpty { return "" }
    if let hit = names[JSKey(id)] { return hit }
    guard let o = try? await api.call("users.info", form: [("user", id)]), case let .object(u)? = o["user"] else { return id }
    let profile = u["profile"]?.objectValue
    let n = [profile?["display_name"], u["real_name"], u["name"]].compactMap { $0?.stringValue }.first { !$0.isEmpty } ?? id
    names[JSKey(id)] = n
    return n
  }

  public func authInfo() async throws -> SlackWebAPI.Auth {
    if let auth { return auth }
    let a = try await api.authTest()
    auth = a
    return a
  }

  /// auth.test as already answered (nil before the first one): no request.
  public var cachedAuth: SlackWebAPI.Auth? { auth }
}

public struct WebAPIReader: SlackReader {
  public let api: SlackWebAPI
  public let directory: SlackDirectory
  public var format: TextFormat { .markdown }
  /// search.messages pages read per query (100 matches each).
  public static let maxSearchPages = 5
  /// conversations.replies pages read per thread (200 messages each).
  public static let maxThreadPages = 5

  public init(api: SlackWebAPI, directory: SlackDirectory? = nil) {
    self.api = api
    self.directory = directory ?? SlackDirectory(api: api)
  }

  private static let tsShape = JSRegex(#"^\d+\.\d+$"#)
  private static let bareMention = JSRegex("<@([UW][A-Z0-9]+)>", "g")

  /// Onboarding: the token must be the approver's own (auth.test user_id == APPROVER_USER_ID).
  public func verifyOwner(approverUserId: String) async throws {
    let a = try await directory.authInfo()
    if a.userId.isEmpty || !jsStrictEquals(a.userId, approverUserId) {
      throw BotError("Slack 토큰의 사용자(\(a.userId))가 APPROVER_USER_ID(\(approverUserId))와 다릅니다")
    }
  }

  /// `<@U123>` → `<@U123|name>` (the connector's form); mentions that already carry a name stay as they are.
  func withNames(_ text: String) async -> String {
    var ids: [String] = []
    for m in Self.bareMention.allMatches(in: text) {
      if let id = m[1], !ids.contains(where: { jsStrictEquals($0, id) }) { ids.append(id) }
    }
    var out = text
    for id in ids { out = jsSplit(out, "<@\(id)>").joined(separator: "<@\(id)|\(await directory.name(id))>") }
    return out
  }

  private func message(_ m: JSObject, channel: String, threadTs: String?, permalink: String) async -> SlackMessage {
    let user = m["user"]?.stringValue ?? ""
    let userName = user.isEmpty ? (m["username"]?.stringValue ?? "") : await directory.name(user)
    return SlackMessage(
      channel: channel, ts: m["ts"]?.stringValue ?? "", threadTs: threadTs, user: user, userName: userName,
      text: await withNames(m["text"]?.stringValue ?? ""), permalink: permalink)
  }

  private func permalink(channel: String, ts: String, threadTs: String?) async -> String {
    guard let a = try? await directory.authInfo(), !a.url.isEmpty else { return "" }
    return Permalink.build(teamUrl: a.url, channel: channel, ts: ts, threadTs: threadTs)
  }

  private static func byTs(_ a: SlackMessage, _ b: SlackMessage) -> Double { jsCompare(a.ts, b.ts) < 0 ? -1 : 1 }

  /// search.messages for one query, newest first, every page up to maxSearchPages: the raw matches (the 500 newest).
  func searchMatches(_ query: String) async throws -> [JSObject] {
    var out: [JSObject] = []
    var page = 1
    while page <= Self.maxSearchPages {
      let o = try await api.call(
        "search.messages", form: [("query", query), ("sort", "timestamp"), ("sort_dir", "desc"), ("count", "100"), ("page", String(page))])
      let messages = o["messages"]?.objectValue
      out += (messages?["matches"]?.arrayValue ?? []).compactMap(\.objectValue)
      let pages = jsToNumber(messages?["paging"]?["pages"])
      if !pages.isFinite || Double(page) >= pages { break }
      page += 1
    }
    return out
  }

  /// A search match kept the way mcpfetch.ts keeps a model-reported one: channel from the permalink (allowed by
  /// `allow`), a ts that matches its permalink, thread_ts from the permalink.
  private func checked(_ m: JSObject, allow: (String) -> Bool) async -> SlackMessage? {
    let link = m["permalink"]?.stringValue ?? ""
    guard let ts = m["ts"]?.stringValue, Self.tsShape.test(ts), let ch = Permalink.channel(fromLink: link), allow(ch),
      jsIncludes(link, "/p\(jsReplaceFirst(ts, ".", ""))")
    else { return nil }
    return await message(m, channel: ch, threadTs: Permalink.threadTs(fromLink: link, ts: ts), permalink: link)
  }

  public func search(channels: [String], after: String, dms: Bool) async throws -> [SlackMessage] {
    var queries = channels.map { "in:<#\($0)> after:\(after)" }
    if dms { queries.append("to:me after:\(after)") }
    var out: [SlackMessage] = []
    var seen = Set<JSKey>()
    for q in queries {
      for m in try await searchMatches(q) {
        guard let msg = await checked(m, allow: { ch in channels.contains { jsStrictEquals($0, ch) } || (dms && SendPolicy.isDM(ch)) }) else { continue }
        if seen.insert(JSKey("\(msg.channel):\(msg.ts)")).inserted { out.append(msg) }
      }
    }
    return out.jsSorted(by: Self.byTs)
  }

  public func searchOwner(channels: [String], owner: String, after: String) async throws -> [SlackMessage] {
    var out: [SlackMessage] = []
    var seen = Set<JSKey>()
    for c in channels {
      for m in try await searchMatches("from:<@\(owner)> in:<#\(c)> after:\(after)") {
        guard let msg = await checked(m, allow: { ch in channels.contains { jsStrictEquals($0, ch) } }), jsStrictEquals(msg.user, owner) else { continue }
        if seen.insert(JSKey("\(msg.channel):\(msg.ts)")).inserted { out.append(msg) }
      }
    }
    return out.jsSorted(by: Self.byTs)
  }

  public func readMessage(channel: String, ts: String) async throws -> SlackMessage? {
    let o = try await api.call(
      "conversations.history", form: [("channel", channel), ("oldest", ts), ("latest", ts), ("inclusive", "true"), ("limit", "1")])
    guard let m = (o["messages"]?.arrayValue ?? []).compactMap(\.objectValue).first(where: { $0["ts"]?.stringValue.map { jsStrictEquals($0, ts) } ?? false })
    else { return nil }
    let thread = m["thread_ts"]?.stringValue.flatMap { jsStrictEquals($0, ts) ? nil : $0 }
    return await message(m, channel: channel, threadTs: thread, permalink: await permalink(channel: channel, ts: ts, threadTs: thread))
  }

  public func readThread(channel: String, threadTs: String) async throws -> [SlackMessage] {
    var raw: [JSObject] = []
    var cursor = ""
    for _ in 0..<Self.maxThreadPages {
      var form = [("channel", channel), ("ts", threadTs), ("limit", "200")]
      if !cursor.isEmpty { form.append(("cursor", cursor)) }
      let o = try await api.call("conversations.replies", form: form)
      raw += (o["messages"]?.arrayValue ?? []).compactMap(\.objectValue)
      cursor = o["response_metadata"]?["next_cursor"]?.stringValue ?? ""
      if cursor.isEmpty { break }
    }
    var out: [SlackMessage] = []
    for m in raw {
      let ts = m["ts"]?.stringValue ?? ""
      out.append(await message(m, channel: channel, threadTs: threadTs, permalink: await permalink(channel: channel, ts: ts, threadTs: threadTs)))
    }
    return out
  }

  public func readRecent(dm channel: String, limit: Int) async throws -> [SlackMessage] {
    if !SendPolicy.isDM(channel) { throw BotError("DM이 아닌 채널: \(channel)") }
    let o = try await api.call("conversations.history", form: [("channel", channel), ("limit", String(limit))])
    var out: [SlackMessage] = []
    for m in (o["messages"]?.arrayValue ?? []).compactMap(\.objectValue) {
      let ts = m["ts"]?.stringValue ?? ""
      let thread = m["thread_ts"]?.stringValue
      out.append(await message(m, channel: channel, threadTs: thread, permalink: await permalink(channel: channel, ts: ts, threadTs: thread)))
    }
    return out.jsSorted(by: Self.byTs)
  }

  public func reactions(channel: String, ts: String) async throws -> [Reaction] {
    let o = try await api.call("reactions.get", form: [("channel", channel), ("timestamp", ts), ("full", "true")])
    return (o["message"]?["reactions"]?.arrayValue ?? []).compactMap { r in
      guard let name = r["name"]?.stringValue else { return nil }
      return Reaction(name: name, users: (r["users"]?.arrayValue ?? []).compactMap(\.stringValue))
    }
  }
}
