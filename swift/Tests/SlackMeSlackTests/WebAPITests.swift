// The Slack Web API transport (plan §4 (b)) against a URLProtocol stub: every request is answered in-process (canInit
// is true for everything, the base URL is .invalid), so no test can ever reach Slack. Token-shaped strings carry FAKE.
import Foundation
import SlackMeGuards
import SlackMeSlack
import SlackMeTesting
import Testing
import os

/// One request as the stub saw it.
struct SeenRequest: Sendable {
  var method: String
  var authorization: String
  var contentType: String
  /// Form fields (reads) in order.
  var form: [(String, String)]
  /// The JSON body (chat.postMessage).
  var json: JSONValue?
  func field(_ k: String) -> String? { form.first { $0.0 == k }?.1 }
}

/// A canned HTTP answer.
struct StubAnswer: Sendable {
  var status = 200
  var headers: [String: String] = ["Content-Type": "application/json"]
  var body: JSONValue
  static func ok(_ fields: JSObject = [:]) -> StubAnswer {
    var o: JSObject = ["ok": true]
    for (k, v) in fields { o[k] = v }
    return StubAnswer(body: .object(o))
  }
}

final class StubURLProtocol: URLProtocol, @unchecked Sendable {
  typealias Handler = @Sendable (SeenRequest) -> StubAnswer
  private static let routes = OSAllocatedUnfairLock<[String: (handler: Handler, seen: [SeenRequest])]>(initialState: [:])

  /// A session whose every request goes to `handler` (keyed by a per-session header), never to the network.
  static func session(_ handler: @escaping Handler) -> (session: URLSession, id: String) {
    let id = UUID().uuidString
    routes.withLock { $0[id] = (handler, []) }
    let cfg = URLSessionConfiguration.ephemeral
    cfg.protocolClasses = [StubURLProtocol.self]
    cfg.httpAdditionalHeaders = ["X-Stub-Id": id]
    return (URLSession(configuration: cfg), id)
  }

  static func seen(_ id: String) -> [SeenRequest] { routes.withLock { $0[id]?.seen ?? [] } }
  static func drop(_ id: String) { routes.withLock { _ = $0.removeValue(forKey: id) } }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    let id = request.value(forHTTPHeaderField: "X-Stub-Id") ?? ""
    var body = Data()
    if let b = request.httpBody {
      body = b
    } else if let stream = request.httpBodyStream {
      stream.open()
      var buf = [UInt8](repeating: 0, count: 65536)
      while true {
        let n = stream.read(&buf, maxLength: buf.count)
        if n <= 0 { break }
        body.append(contentsOf: buf[0..<n])
      }
      stream.close()
    }
    let contentType = request.value(forHTTPHeaderField: "Content-Type") ?? ""
    var form: [(String, String)] = []
    var json: JSONValue?
    if contentType.hasPrefix("application/json") {
      json = try? JSONParser.parse(utf8: Array(body))
    } else {
      for pair in String(decoding: body, as: UTF8.self).split(separator: "&") {
        let kv = pair.split(separator: "=", maxSplits: 1).map { String($0).removingPercentEncoding ?? "" }
        form.append((kv[0], kv.count > 1 ? kv[1] : ""))
      }
    }
    let seen = SeenRequest(
      method: request.url?.lastPathComponent ?? "", authorization: request.value(forHTTPHeaderField: "Authorization") ?? "", contentType: contentType,
      form: form, json: json)
    guard let handler = Self.routes.withLock({ r -> Handler? in
      r[id]?.seen.append(seen)
      return r[id]?.handler
    }) else {
      client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
      return
    }
    let a = handler(seen)
    let resp = HTTPURLResponse(url: request.url!, statusCode: a.status, httpVersion: "HTTP/1.1", headerFields: a.headers)!
    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(JSONWriter.stringify(a.body).utf8))
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}

private let TOKEN = "xoxp-FAKE-0000-0000"
private let BASE = "https://slack.invalid/api/"

/// Sleeps the 429 path asks for, recorded instead of slept.
private final class Sleeps: Sendable {
  private let s = OSAllocatedUnfairLock<[Duration]>(initialState: [])
  var all: [Duration] { s.withLock { $0 } }
  var sleep: @Sendable (Duration) async throws -> Void { { d in self.s.withLock { $0.append(d) } } }
}

private struct WebRig {
  let id: String
  let api: SlackWebAPI
  let sleeps = Sleeps()
  init(maxRetries: Int = 5, _ handler: @escaping StubURLProtocol.Handler) {
    let (session, id) = StubURLProtocol.session(handler)
    self.id = id
    let sl = sleeps
    api = SlackWebAPI(token: TOKEN, session: session, baseURL: BASE, maxRetries: maxRetries, sleep: sl.sleep)
  }
  var seen: [SeenRequest] { StubURLProtocol.seen(id) }
  func done() { StubURLProtocol.drop(id) }
}

private let USERS: [String: JSONValue] = [
  "U0FAKEUSER1": ["id": "U0FAKEUSER1", "name": "lee.fake", "real_name": "Lee Fake", "profile": ["display_name": "lee"]],
  "U0FAKEUSER2": ["id": "U0FAKEUSER2", "name": "kim.fake", "real_name": "Kim Fake", "profile": ["display_name": ""]],
  "U0FAKEOWNER": ["id": "U0FAKEOWNER", "name": "alex.fake", "profile": [:]],
]

/// A small fake workspace: users.info, auth.test and whatever `extra` answers.
private func workspace(_ extra: @escaping @Sendable (SeenRequest) -> StubAnswer?) -> StubURLProtocol.Handler {
  { r in
    if let a = extra(r) { return a }
    switch r.method {
    case "users.info":
      guard let u = USERS[r.field("user") ?? ""] else { return StubAnswer(body: ["ok": false, "error": "user_not_found"]) }
      return .ok(["user": u])
    case "auth.test": return .ok(["user_id": "U0FAKEOWNER", "team_id": "T0FAKETEAM", "url": "https://example.slack.com/"])
    default: return StubAnswer(body: ["ok": false, "error": "unknown_method"])
    }
  }
}

private func match(_ ch: String, _ ts: String, thread: String? = nil, user: String = "U0FAKEUSER1", text: String) -> JSONValue {
  ["channel": ["id": .string(ch)], "ts": .string(ts), "user": .string(user), "text": .string(text), "permalink": .string(SlackTest.link(ch, ts, thread: thread))]
}

@Suite("web api", .serialized)
struct WebAPITests {
  @Test("search: mcpfetch's queries, channel from the permalink, ts must match it, thread_ts from it; names and <@U…|name> mentions")
  func search() async throws {
    let rig = WebRig(workspace { r in
      guard r.method == "search.messages" else { return nil }
      switch r.field("query") ?? "" {
      case "in:<#C0FAKECHAN1> after:2026-01-14":
        let page = r.field("page") ?? "1"
        let matches: [JSONValue] = page == "1"
          ? [
            match("C0FAKECHAN1", "1700000300.000300", text: "<@U0FAKEOWNER> 이거 봐주실래요? <@U0FAKEUSER2>"),
            match("C0FAKECHAN1", "1700000100.000100", thread: "1700000000.000001", user: "U0FAKEUSER2", text: "a reply"),
            match("C0FAKEOTHR1", "1700000400.000400", text: "a permalink to another channel"),
          ]
          : [
            ["channel": ["id": "C0FAKECHAN1"], "ts": "1700000500.000500", "text": "ts not in its link", "permalink": .string(SlackTest.link("C0FAKECHAN1", "1700000599.000599"))],
            ["ts": "1700000600.000600", "text": "no link"],
          ]
        return .ok(["messages": ["matches": .array(matches), "paging": ["pages": 2, "page": .number(Double(page) ?? 1)]]])
      case "to:me after:2026-01-14":
        return .ok(["messages": ["matches": [match("D0FAKEDM123", "1700000200.000200", text: "dm <@U0FAKEUSER1|already named>")], "paging": ["pages": 1]]])
      default:
        return .ok(["messages": ["matches": [], "paging": [:]]])
      }
    })
    defer { rig.done() }
    let reader = WebAPIReader(api: rig.api)
    let got = try await reader.search(channels: ["C0FAKECHAN1", "C0FAKECHAN2"], after: "2026-01-14", dms: true)
    #expect(got.map(\.ts) == ["1700000100.000100", "1700000200.000200", "1700000300.000300"])
    #expect(got[0] == SlackMessage(
      channel: "C0FAKECHAN1", ts: "1700000100.000100", threadTs: "1700000000.000001", user: "U0FAKEUSER2", userName: "Kim Fake", text: "a reply",
      permalink: SlackTest.link("C0FAKECHAN1", "1700000100.000100", thread: "1700000000.000001")))
    #expect(got[1].channel == "D0FAKEDM123" && got[1].userName == "lee" && got[1].text == "dm <@U0FAKEUSER1|already named>")
    #expect(got[2].text == "<@U0FAKEOWNER|alex.fake> 이거 봐주실래요? <@U0FAKEUSER2|Kim Fake>")
    let searches = rig.seen.filter { $0.method == "search.messages" }
    #expect(searches.map { $0.field("query") ?? "" } == ["in:<#C0FAKECHAN1> after:2026-01-14", "in:<#C0FAKECHAN1> after:2026-01-14", "in:<#C0FAKECHAN2> after:2026-01-14", "to:me after:2026-01-14"])
    #expect(searches.allSatisfy { $0.field("sort") == "timestamp" && $0.field("count") == "100" })
    #expect(rig.seen.filter { $0.method == "users.info" }.count == 3, "names are cached")
    #expect(rig.seen.allSatisfy { $0.authorization == "Bearer \(TOKEN)" && $0.contentType == "application/x-www-form-urlencoded" })
    // Without dms, a DM permalink is dropped.
    let noDM = try await reader.search(channels: ["C0FAKECHAN1"], after: "2026-01-14", dms: false)
    #expect(!noDM.contains { $0.channel == "D0FAKEDM123" })
  }

  @Test("a 429 waits Retry-After and retries; too many 429s fail as ratelimited; the token never shows in an error")
  func rateLimit() async throws {
    let count = OSAllocatedUnfairLock(initialState: 0)
    let rig = WebRig(maxRetries: 2, workspace { r in
      guard r.method == "reactions.get" else { return nil }
      let n = count.withLock { c -> Int in
        c += 1
        return c
      }
      if n <= 2 { return StubAnswer(status: 429, headers: ["Retry-After": n == 1 ? "7" : "garbage"], body: ["ok": false, "error": "ratelimited"]) }
      return .ok(["message": ["reactions": [["name": "white_check_mark", "users": ["U0FAKEOWNER"], "count": 1]]]])
    })
    defer { rig.done() }
    let reader = WebAPIReader(api: rig.api)
    #expect(try await reader.reactions(channel: "C0FAKECHAN1", ts: "1700000000.000100") == [Reaction(name: "white_check_mark", users: ["U0FAKEOWNER"])])
    #expect(rig.sleeps.all == [.seconds(7), .seconds(1)])
    #expect(rig.seen.last?.field("full") == "true")
    let always = WebRig(maxRetries: 2) { _ in StubAnswer(status: 429, headers: ["Retry-After": "1"], body: ["ok": false]) }
    defer { always.done() }
    do {
      _ = try await WebAPIReader(api: always.api).reactions(channel: "C0FAKECHAN1", ts: "1.2")
      Issue.record("must fail")
    } catch {
      #expect(jsMessage(error) == "Slack reactions.get 실패: ratelimited")
      #expect(!jsIncludes(jsMessage(error), TOKEN))
    }
    #expect(always.seen.count == 3)
  }

  @Test("Slack errors and HTTP failures surface as `Slack <method> 실패: <code>`")
  func errors() async throws {
    let rig = WebRig { r in
      r.method == "conversations.replies" ? StubAnswer(body: ["ok": false, "error": "channel_not_found"]) : StubAnswer(status: 500, body: [:])
    }
    defer { rig.done() }
    let reader = WebAPIReader(api: rig.api)
    await #expect(throws: SlackWebAPI.APIError(method: "conversations.replies", error: "channel_not_found")) {
      try await reader.readThread(channel: "C0FAKECHAN1", threadTs: "1.2")
    }
    await #expect(throws: SlackWebAPI.APIError(method: "conversations.history", error: "http_500")) {
      try await reader.readMessage(channel: "C0FAKECHAN1", ts: "1.2")
    }
  }

  @Test("readThread pages with the cursor; readMessage reads exactly ts; readRecent is DM-only and oldest first")
  func reads() async throws {
    let rig = WebRig(workspace { r in
      switch r.method {
      case "conversations.replies":
        if r.field("cursor") == nil {
          return .ok(["messages": [["ts": "1700000000.000100", "user": "U0FAKEUSER1", "text": "parent"]], "response_metadata": ["next_cursor": "c2"]])
        }
        return .ok(["messages": [["ts": "1700000000.000200", "user": "U0FAKEUSER2", "text": "reply <@U0FAKEUSER1>"]], "response_metadata": ["next_cursor": ""]])
      case "conversations.history":
        if r.field("channel") == "D0FAKEDM123" {
          return .ok(["messages": [["ts": "1700000000.000300", "user": "U0FAKEUSER1", "text": "newer"], ["ts": "1700000000.000200", "user": "U0FAKEOWNER", "text": "older", "thread_ts": "1700000000.000200"]]])
        }
        return .ok(["messages": [["ts": "1700000000.000100", "user": "U0FAKEUSER1", "text": "the one", "thread_ts": "1700000000.000100", "reply_count": 2]]])
      default: return nil
      }
    })
    defer { rig.done() }
    let reader = WebAPIReader(api: rig.api)
    let thread = try await reader.readThread(channel: "C0FAKECHAN1", threadTs: "1700000000.000100")
    #expect(thread.map(\.text) == ["parent", "reply <@U0FAKEUSER1|lee>"])
    #expect(thread.allSatisfy { $0.threadTs == "1700000000.000100" })
    #expect(thread[1].permalink == SlackTest.link("C0FAKECHAN1", "1700000000.000200", thread: "1700000000.000100"))
    let one = try #require(try await reader.readMessage(channel: "C0FAKECHAN1", ts: "1700000000.000100"))
    #expect(one.threadTs == nil && one.text == "the one" && one.permalink == SlackTest.link("C0FAKECHAN1", "1700000000.000100"))
    let hist = rig.seen.first { $0.method == "conversations.history" }
    #expect(hist?.field("oldest") == "1700000000.000100" && hist?.field("latest") == "1700000000.000100" && hist?.field("inclusive") == "true")
    #expect(try await reader.readMessage(channel: "C0FAKECHAN1", ts: "1700000000.000999") == nil)
    let recent = try await reader.readRecent(dm: "D0FAKEDM123", limit: 12)
    #expect(recent.map(\.text) == ["older", "newer"])
    #expect(recent[0].threadTs == "1700000000.000200", "as mcpfetch readRecent: thread_ts kept even when it equals ts")
    let before = rig.seen.count
    await #expect(throws: BotError("DM이 아닌 채널: C0FAKECHAN1")) { try await reader.readRecent(dm: "C0FAKECHAN1", limit: 12) }
    #expect(rig.seen.count == before, "no request for a non-DM")
  }

  @Test("verifyOwner: the token must belong to APPROVER_USER_ID")
  func verifyOwner() async throws {
    let rig = WebRig(workspace { _ in nil })
    defer { rig.done() }
    let reader = WebAPIReader(api: rig.api)
    try await reader.verifyOwner(approverUserId: "U0FAKEOWNER")
    await #expect(throws: BotError("Slack 토큰의 사용자(U0FAKEOWNER)가 APPROVER_USER_ID(U0FAKEOTHER)와 다릅니다")) {
      try await reader.verifyOwner(approverUserId: "U0FAKEOTHER")
    }
  }
}

@Suite("web api poster", .serialized)
struct WebAPIPosterTests {
  private struct Rig {
    let root: TempDataRoot
    let web: WebRig
    /// auth.test on a session of its own (the posting rig sees only chat.postMessage): the token is the approver's.
    let auth: WebRig
    let poster: WebAPIPoster
    init(_ handler: @escaping StubURLProtocol.Handler) async throws {
      root = try TempDataRoot()
      web = WebRig(handler)
      auth = WebRig(workspace { _ in nil })
      let directory = SlackDirectory(api: auth.api)
      _ = try await directory.authInfo()
      poster = WebAPIPoster(api: web.api, paths: root.paths, directory: directory, approverUserId: "U0FAKEOWNER")
    }
    var outbox: Outbox { Outbox(stateDir: root.paths.stateDir) }
    func remove() {
      root.remove()
      web.done()
      auth.done()
    }
  }

  private static func posted(_ split: [String] = []) -> StubURLProtocol.Handler {
    { r in
      guard r.method == "chat.postMessage" else { return StubAnswer(body: ["ok": false, "error": "unexpected"]) }
      return .ok(["channel": r.json?["channel"] ?? .null, "ts": "1700000000.000900", "split_message_timestamps": .strings(split)])
    }
  }

  @Test("exact sealed text: chat.postMessage with markdown_text and thread_ts (never reply_broadcast), once")
  func exact() async throws {
    let r = try await Rig(Self.posted())
    defer { r.remove() }
    let sealed = try r.outbox.seal(channel: "C0FAKECHAN1", threadTs: "1700000000.000100", text: "**굵게** 답변\n- 하나")
    #expect(try await r.poster.post(sealed, verifyOnly: false) == "1700000000.000900")
    let req = try #require(r.web.seen.first)
    #expect(req.method == "chat.postMessage" && req.contentType == "application/json; charset=utf-8" && req.authorization == "Bearer \(TOKEN)")
    #expect(req.json == ["channel": "C0FAKECHAN1", "markdown_text": "**굵게** 답변\n- 하나", "thread_ts": "1700000000.000100"])
    // Single use: the same sealed post is refused before any HTTP call.
    await #expect(throws: BotError("send-guard: \(Outbox.notInOutbox)")) { try await r.poster.post(sealed, verifyOnly: false) }
    #expect(r.web.seen.count == 1)
  }

  @Test("the policy runs in-process before HTTP: no request for a refused post; the config is re-read per post")
  func policyFirst() async throws {
    let r = try await Rig(Self.posted())
    defer { r.remove() }
    let top = try r.outbox.seal(channel: "C0FAKECHAN1", threadTs: "", text: "top-level in a channel")
    await #expect(throws: BotError("send-guard: 채널에는 스레드 답글(thread_ts)만 허용됩니다")) { try await r.poster.post(top, verifyOnly: false) }
    let user = try r.outbox.seal(channel: "U0FAKEUSER1", threadTs: "", text: "to a user id")
    await #expect(throws: BotError("send-guard: 채널(C…/G…) 또는 DM(D…)이 아닌 곳으로는 보내지 않습니다")) { try await r.poster.post(user, verifyOnly: false) }
    // The owner drops C0FAKECHAN1 from the allowlist while the bot runs: the next post is refused at once.
    let p = try r.outbox.seal(channel: "C0FAKECHAN1", threadTs: "1.2", text: "after the config change")
    try FS.writeFile(r.root.paths.configFile, #"{"trigger":{"channels":["C0FAKECHAN2"],"dms":true}}"#)
    await #expect(throws: BotError("send-guard: 허용 목록에 없는 채널입니다: C0FAKECHAN1")) { try await r.poster.post(p, verifyOnly: false) }
    try FS.writeFile(r.root.paths.configFile, "{broken")
    let dm = try r.outbox.seal(channel: "D0FAKEDM123", threadTs: "", text: "dm")
    do {
      _ = try await r.poster.post(dm, verifyOnly: false)
      Issue.record("a broken config must block")
    } catch {
      #expect(jsMessage(error).hasPrefix("send-guard: 가드 오류라 막았습니다: "))
    }
    #expect(r.web.seen.isEmpty)
  }

  @Test("a DM top-level post has no thread_ts; split parts are recorded as our own posts")
  func dmAndSplit() async throws {
    let r = try await Rig(Self.posted(["1700000000.000900", "1700000000.000901", "1700000000.000902"]))
    defer { r.remove() }
    let dm = try r.outbox.seal(channel: "D0FAKEDM123", threadTs: "", text: String(repeating: "긴 답변 ", count: 900))
    #expect(try await r.poster.post(dm, verifyOnly: false) == "1700000000.000900")
    #expect(r.web.seen.first?.json?["thread_ts"] == nil)
    let log = PostedLog(stateDir: r.root.paths.stateDir)
    #expect(log.isOwnPost(PostedMessage(text: "unrelated", ts: "1700000000.000901", channel: "D0FAKEDM123")))
    #expect(log.isOwnPost(PostedMessage(text: "unrelated", ts: "1700000000.000902", channel: "D0FAKEDM123")))
  }

  @Test("over 12,000 characters is refused before the policy consumes anything; verifyOnly never sends")
  func limitsAndVerify() async throws {
    let r = try await Rig(Self.posted())
    defer { r.remove() }
    let long = try r.outbox.seal(channel: "C0FAKECHAN1", threadTs: "1.2", text: String(repeating: "x", count: 12_001))
    await #expect(throws: BotError("markdown_text는 12000자까지예요 (12001자)")) { try await r.poster.post(long, verifyOnly: false) }
    #expect(r.outbox.hasUnused(channel: "C0FAKECHAN1", threadTs: "1.2", text: String(repeating: "x", count: 12_001)))
    let p = try r.outbox.seal(channel: "C0FAKECHAN1", threadTs: "1.2", text: "verify me")
    #expect(try await r.poster.post(p, verifyOnly: true) == nil)
    #expect(jsEndsWith(try FS.readText(r.root.paths.state("guard-verify.log")), " MATCH len=9\n"))
    #expect(r.outbox.hasUnused(channel: "C0FAKECHAN1", threadTs: "1.2", text: "verify me"))
    #expect(r.web.seen.isEmpty)
  }

  @Test("the transport needs the owner's user token (xoxp-) from the bot env")
  func transport() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    await #expect(throws: BotError("SLACK_USER_TOKEN(xoxp-…)이 없습니다 (.env 확인)")) {
      try await WebAPITransport.make(paths: root.paths, env: root.env(), approverUserId: "U0FAKEOWNER")
    }
    await #expect(throws: BotError("SLACK_USER_TOKEN(xoxp-…)이 없습니다 (.env 확인)")) {
      try await WebAPITransport.make(paths: root.paths, env: root.env(["SLACK_USER_TOKEN": "xoxb-FAKE"]), approverUserId: "U0FAKEOWNER")
    }
    let (session, id) = StubURLProtocol.session(workspace { _ in nil })
    defer { StubURLProtocol.drop(id) }
    let (reader, _) = try await WebAPITransport.make(
      paths: root.paths, env: root.env(["SLACK_USER_TOKEN": TOKEN]), approverUserId: "U0FAKEOWNER", session: URLSessionBox(session))
    #expect(reader.format == .markdown)
  }
}
