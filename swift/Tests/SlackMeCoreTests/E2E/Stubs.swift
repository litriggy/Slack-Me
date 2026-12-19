// End-to-end support (wave 2): the outermost edges the real composition root talks to, all local and recording.
//   - the pack is config now (LocalPack): the e2e config names stub MCP servers (slackme-test-stub mcp) whose every
//     received message, with its environment, is on file — so every pack execute is on file;
//   - stub `claude` and `gh` (StubCLI records argv/env/cwd/stdin) whose replies come from slackme-test-stub: an
//     argv-dispatching model of the CLIs that runs the REAL --settings hook commands (slackme-guard) on the
//     simulated tool call, exactly as Claude Code would, and serves Slack reads from world.json;
//   - a URLProtocol Slack Web API over the same world.
// Invented data only (FAKE ids, example.* hosts). No Node: everything here is this package's own build.
import Darwin
import Foundation
import os
import SlackMeKit
import SlackMeTesting

enum E2EStage {
  /// slackme-guard built next to this test bundle.
  static var guardBinary: String? {
    TestProducts.executable("slackme-guard")
  }

  /// The test-support executable: the stub claude/gh and the stub MCP server.
  static var testStub: String? {
    TestProducts.executable("slackme-test-stub")
  }

  /// The staged code root: the checkout's templates only (the Swift bot reads nothing else from it here). Made once
  /// per test run; read-only for the tests. The checkout's own code root is never the bot's.
  static let codeRoot: String = {
    do {
      let base = try TempDataRoot.makeTempDir("slackme-e2estage-")
      try FileManager.default.copyItem(atPath: JSPath.join(TestRepo.root, "templates"), toPath: JSPath.join(base, "templates"))
      return base
    } catch {
      fatalError("cannot stage the e2e code root: \(error)")
    }
  }()
}

/// One recorded CLI call, classified. Anything a test did not expect is `.unknown`.
enum StubKind: Equatable {
  case version, canary, hookCanary, slackRead, model, ghRead
  /// `claude auth status` (the bot's boot login check).
  case authStatus
  /// External effects.
  case slackSend, docsWrite, sitePublish, siteStop, ghWrite
  case unknown(String)

  static func claude(_ c: StubCall) -> StubKind {
    let a = c.arguments
    if a.first == "--version" { return .version }
    if a.starts(with: ["auth", "status"]) { return .authStatus }
    if a.first == "stop" || a.first == "rm" { return .siteStop }
    if a.contains("--bg") { return .sitePublish }
    let tools = Self.allowedTools(a)
    if tools.contains("mcp__claude_ai_Slack__slack_send_message") {
      return c.environment["SEND_GUARD_VERIFY"] == "1" ? .canary : .slackSend
    }
    if tools.contains(where: { $0.hasPrefix("mcp__claude_ai_Claude_Docs__") }) { return .docsWrite }
    let reads = ["slack_search_public_and_private", "slack_read_thread", "slack_read_channel", "slack_get_reactions"].map { "mcp__claude_ai_Slack__\($0)" }
    if !tools.isEmpty && tools.allSatisfy({ reads.contains($0) }) { return .slackRead }
    let settings = a.firstIndex(of: "--settings").flatMap { $0 + 1 < a.count ? a[$0 + 1] : nil } ?? ""
    if tools.count == 1 && (tools[0] == "Read" || tools[0].hasPrefix("Read(")) && settings.contains(" verify --data-root ") { return .hookCanary }
    // A model run: no connector tool (the pack's read-only MCP tools of an answering run are fine).
    if a.first == "-p" && !tools.contains(where: { $0.hasPrefix("mcp__claude_ai_") }) { return .model }
    return .unknown(a.joined(separator: " "))
  }

  static func gh(_ c: StubCall) -> StubKind {
    let a = c.arguments
    if let i = a.firstIndex(of: "-X"), i + 1 < a.count, a[i + 1] != "GET" { return .ghWrite }
    if a.starts(with: ["pr", "view"]) || a == ["api", "user", "--jq", ".login"] { return .ghRead }
    if a.first == "api" && a.contains("--paginate") && !a.contains("-X") { return .ghRead }
    return .unknown(a.joined(separator: " "))
  }

  static func allowedTools(_ a: [String]) -> [String] {
    guard let i = a.firstIndex(of: "--allowedTools") else { return [] }
    var out: [String] = []
    for x in a[(i + 1)...] {
      if x.hasPrefix("--") { break }
      out += x.split(separator: ",").map(String.init)
    }
    return out
  }

  var isEffect: Bool {
    switch self {
    case .slackSend, .docsWrite, .sitePublish, .siteStop, .ghWrite: true
    default: false
    }
  }
}

/// Slack as the stubs see it: messages, reactions; written to world.json for the stub CLIs and served over HTTP.
struct SlackWorld: Sendable {
  struct Message: Sendable {
    var channel: String
    var ts: String
    var threadTs: String?
    var user: String
    var userName: String
    var text: String
  }
  var version = "2.1.346 (Claude Code)"
  var messages: [Message] = []
  var reactions: [String: [(name: String, users: [String])]] = [:]
  /// [[X1]] marker → the answering model's whole reply; the scope gate's verdict (default in_scope); the router's JSON
  /// (default quick, no ack).
  var answers: [String: String] = [:]
  var scopes: [String: String] = [:]
  var routes: [String: String] = [:]
  var headSha = "0123456789abcdef0123456789abcdef01234567"
  /// What `claude auth status` answers (nil: logged in to claude.ai).
  var auth: JSONValue?

  var json: JSONValue {
    var r = JSObject()
    for (ts, list) in reactions {
      r[ts] = .array(list.map { ["name": .string($0.name), "users": .array($0.users.map(JSONValue.string))] })
    }
    return [
      "version": .string(version), "headSha": .string(headSha),
      "messages": .array(messages.map { m in
        var o: JSObject = ["channel": .string(m.channel), "ts": .string(m.ts), "user": .string(m.user), "user_name": .string(m.userName), "text": .string(m.text)]
        if let t = m.threadTs { o["thread_ts"] = .string(t) }
        return .object(o)
      }),
      "reactions": .object(r),
      "answers": .object(answers.reduce(into: JSObject()) { $0[$1.key] = .string($1.value) }),
      "scopes": .object(scopes.reduce(into: JSObject()) { $0[$1.key] = .string($1.value) }),
      "routes": .object(routes.reduce(into: JSObject()) { $0[$1.key] = .string($1.value) }),
      "auth": auth ?? .null,
    ]
  }

  static func permalink(_ m: Message) -> String {
    "https://example.slack.com/archives/\(m.channel)/p\(jsReplaceFirst(m.ts, ".", ""))"
      + (m.threadTs.map { $0 == m.ts ? "" : "?thread_ts=\($0)&cid=\(m.channel)" } ?? "")
  }
}

/// The Slack Web API over a SlackWorld: every request recorded; only the methods the reader uses and chat.postMessage
/// answer, anything else fails the request.
final class SlackHTTP: URLProtocol, @unchecked Sendable {
  struct Seen: Sendable {
    var method: String
    var form: [String: String]
    var json: JSONValue?
  }
  private struct Route {
    var world: SlackWorld
    var seen: [Seen]
    var owner: String
  }
  private static let routes = OSAllocatedUnfairLock<[String: Route]>(initialState: [:])

  static func session(world: SlackWorld, owner: String) -> (session: URLSession, id: String) {
    let id = UUID().uuidString
    routes.withLock { $0[id] = Route(world: world, seen: [], owner: owner) }
    let cfg = URLSessionConfiguration.ephemeral
    cfg.protocolClasses = [SlackHTTP.self]
    cfg.httpAdditionalHeaders = ["X-Stub-Id": id]
    return (URLSession(configuration: cfg), id)
  }
  static func update(_ id: String, _ world: SlackWorld) { routes.withLock { $0[id]?.world = world } }
  static func seen(_ id: String) -> [Seen] { routes.withLock { $0[id]?.seen ?? [] } }
  static func drop(_ id: String) { routes.withLock { _ = $0.removeValue(forKey: id) } }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}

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
    let method = request.url?.lastPathComponent ?? ""
    var form: [String: String] = [:]
    var json: JSONValue?
    if (request.value(forHTTPHeaderField: "Content-Type") ?? "").hasPrefix("application/json") {
      json = try? JSONParser.parse(utf8: Array(body))
    } else {
      for pair in String(decoding: body, as: UTF8.self).split(separator: "&") {
        let kv = pair.split(separator: "=", maxSplits: 1).map { String($0).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? "" }
        form[kv[0]] = kv.count > 1 ? kv[1] : ""
      }
    }
    let seen = Seen(method: method, form: form, json: json)
    let answer: JSONValue = Self.routes.withLock { routes -> JSONValue in
      guard var r = routes[id] else { return ["ok": false, "error": "no_stub"] }
      r.seen.append(seen)
      let n = r.seen.count
      routes[id] = r
      return Self.answer(method: seen.method, form: seen.form, world: r.world, owner: r.owner, n: n)
    }
    let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(JSONWriter.stringify(answer).utf8))
    client?.urlProtocolDidFinishLoading(self)
  }

  private static func shaped(_ m: SlackWorld.Message, withChannel: Bool) -> JSONValue {
    var o: JSObject = ["ts": .string(m.ts), "user": .string(m.user), "text": .string(m.text)]
    if let t = m.threadTs { o["thread_ts"] = .string(t) }
    if withChannel {
      o["channel"] = ["id": .string(m.channel)]
      o["permalink"] = .string(SlackWorld.permalink(m))
    }
    return .object(o)
  }

  static func answer(method: String, form: [String: String], world: SlackWorld, owner: String, n: Int) -> JSONValue {
    switch method {
    case "auth.test":
      return ["ok": true, "user_id": .string(owner), "team_id": "TFAKE00001", "url": "https://example.slack.com/"]
    case "search.messages":
      return ["ok": true, "messages": ["matches": .array(world.messages.map { shaped($0, withChannel: true) }), "paging": ["pages": 1]]]
    case "conversations.replies":
      let t = form["ts"] ?? ""
      return ["ok": true, "messages": .array(world.messages.filter { $0.ts == t || $0.threadTs == t }.map { shaped($0, withChannel: false) })]
    case "conversations.history":
      let ch = form["channel"] ?? ""
      let lo = form["oldest"].map(jsNumber), hi = form["latest"].map(jsNumber)
      let list = world.messages.filter { m in m.channel == ch && (lo == nil || (jsNumber(m.ts) >= lo! && jsNumber(m.ts) <= hi!)) }
      return ["ok": true, "messages": .array(list.map { shaped($0, withChannel: false) })]
    case "reactions.get":
      let list = world.reactions[form["timestamp"] ?? ""] ?? []
      return ["ok": true, "message": ["reactions": .array(list.map { ["name": .string($0.name), "users": .array($0.users.map(JSONValue.string))] })]]
    case "users.info":
      let u = form["user"] ?? ""
      let name = world.messages.first { $0.user == u }?.userName ?? u
      return ["ok": true, "user": ["id": .string(u), "name": .string(name), "real_name": .string(name), "profile": ["display_name": .string(name)]]]
    case "chat.postMessage":
      return ["ok": true, "ts": .string("1700009100.\(String(format: "%06d", n))")]
    default:
      return ["ok": false, "error": "unknown_method"]
    }
  }
}
