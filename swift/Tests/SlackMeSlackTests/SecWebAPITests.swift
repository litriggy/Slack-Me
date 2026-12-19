// Wave-2 security fixes for the Slack Web API transport (REVIEW-W2 M5, M6, L3), against the URLProtocol stub of
// WebAPITests.swift: every request is answered in-process, none can reach Slack. Token-shaped strings carry FAKE.
import Foundation
import SlackMeSlack
import SlackMeTesting
import Testing
import os

private let TOKEN = "xoxp-FAKE-0000-0002"
private let OWNER = "U0FAKEOWNER"

/// Waits a 429 asks for, recorded instead of slept.
private final class SecWaits: Sendable {
  private let w = OSAllocatedUnfairLock<[Duration]>(initialState: [])
  var all: [Duration] { w.withLock { $0 } }
  var sleep: @Sendable (Duration) async throws -> Void { { d in self.w.withLock { $0.append(d) } } }
}

/// One stub session.
private struct SecStub {
  let session: URLSession
  let id: String
  init(_ handler: @escaping StubURLProtocol.Handler) { (session, id) = StubURLProtocol.session(handler) }
  var seen: [SeenRequest] { StubURLProtocol.seen(id) }
  func api(maxRetries: Int = 5, sleep: @escaping @Sendable (Duration) async throws -> Void = { _ in }) -> SlackWebAPI {
    SlackWebAPI(token: TOKEN, session: session, baseURL: "https://slack.invalid/api/", maxRetries: maxRetries, sleep: sleep)
  }
  func done() { StubURLProtocol.drop(id) }
}

/// `n` matches in one channel, ts 1700000001.000100 … 1700000000+n, answered page by page in the order asked.
private func channelHistory(_ channel: String, count n: Int, authUser: String = OWNER, user: String = "U0FAKEUSER1") -> StubURLProtocol.Handler {
  { r in
    switch r.method {
    case "auth.test": return .ok(["user_id": .string(authUser), "team_id": "T0FAKETEAM", "url": "https://example.slack.com/"])
    case "users.info": return .ok(["user": ["id": .string(r.field("user") ?? ""), "name": "someone.fake"]])
    case "search.messages":
      let all = (1...max(n, 1)).prefix(n).map { "\(1_700_000_000 + $0).000100" }
      let ordered = r.field("sort_dir") == "desc" ? Array(all.reversed()) : all
      let page = Int(r.field("page") ?? "1") ?? 1
      let slice = ordered.dropFirst((page - 1) * 100).prefix(100)
      let matches: [JSONValue] = slice.map { ts in
        [
          "channel": ["id": .string(channel)], "ts": .string(ts), "user": .string(user), "text": .string("message \(ts)"),
          "permalink": .string(SlackTest.link(channel, ts)),
        ]
      }
      return .ok(["messages": ["matches": .array(matches), "paging": ["pages": .number(Double((n + 99) / 100)), "page": .number(Double(page))]]])
    default:
      return StubAnswer(body: ["ok": false, "error": "unknown_method"])
    }
  }
}

@Suite("web api: wave-2 security", .serialized)
struct SecWebAPITests {
  // M5
  @Test("search reads newest first: a channel busier than five pages still gives its newest messages (oldest first)")
  func newestFirst() async throws {
    let stub = SecStub(channelHistory("C0FAKECHAN1", count: 700))
    defer { stub.done() }
    let got = try await WebAPIReader(api: stub.api()).search(channels: ["C0FAKECHAN1"], after: "2026-01-14", dms: false)
    let searches = stub.seen.filter { $0.method == "search.messages" }
    #expect(searches.count == 5 && searches.allSatisfy { $0.field("sort_dir") == "desc" && $0.field("sort") == "timestamp" })
    #expect(got.count == 500)
    #expect(got.last?.ts == "1700000700.000100", "the newest message is there (sort_dir=asc returned the oldest 500 and never it)")
    #expect(got.first?.ts == "1700000201.000100")
    #expect(got.map(\.ts) == got.map(\.ts).sorted(), "handed to the loop oldest first")
  }

  // M5
  @Test("searchOwner reads newest first too, at most 5 pages, and hands the owner's messages back oldest first")
  func ownerNewestFirst() async throws {
    let stub = SecStub(channelHistory("C0FAKECHAN1", count: 700, user: OWNER))
    defer { stub.done() }
    let got = try await WebAPIReader(api: stub.api()).searchOwner(channels: ["C0FAKECHAN1"], owner: OWNER, after: "2026-01-14")
    let searches = stub.seen.filter { $0.method == "search.messages" }
    #expect(searches.count == 5 && searches.allSatisfy { $0.field("sort_dir") == "desc" })
    #expect(searches.first?.field("query") == "from:<@\(OWNER)> in:<#C0FAKECHAN1> after:2026-01-14")
    #expect(got.count == 500 && got.first?.ts == "1700000201.000100" && got.last?.ts == "1700000700.000100")
    #expect(got.map(\.ts) == got.map(\.ts).sorted())
  }

  // M6
  @Test("the transport verifies the token's owner itself: another user, or no answer, fails boot")
  func transportVerifies() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let env = root.env(["SLACK_USER_TOKEN": TOKEN])
    let other = SecStub(channelHistory("C0FAKECHAN1", count: 1, authUser: "U0FAKEOTHER"))
    defer { other.done() }
    await #expect(throws: BotError("Slack 토큰의 사용자(U0FAKEOTHER)가 APPROVER_USER_ID(\(OWNER))와 다릅니다")) {
      try await WebAPITransport.make(paths: root.paths, env: env, approverUserId: OWNER, session: URLSessionBox(other.session))
    }
    let broken = SecStub { _ in StubAnswer(body: ["ok": false, "error": "invalid_auth"]) }
    defer { broken.done() }
    await #expect(throws: SlackWebAPI.APIError(method: "auth.test", error: "invalid_auth")) {
      try await WebAPITransport.make(paths: root.paths, env: env, approverUserId: OWNER, session: URLSessionBox(broken.session))
    }
    let empty = SecStub(channelHistory("C0FAKECHAN1", count: 1, authUser: ""))
    defer { empty.done() }
    await #expect(throws: BotError.self, "an empty approver never matches") {
      try await WebAPITransport.make(paths: root.paths, env: env, approverUserId: "", session: URLSessionBox(empty.session))
    }
  }

  // M6
  @Test("the poster posts only as the verified approver: unverified or another user → refused before anything is consumed or sent")
  func posterRefuses() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let outbox = Outbox(stateDir: root.paths.stateDir)
    let posted: StubURLProtocol.Handler = { r in
      r.method == "chat.postMessage" ? .ok(["ts": "1700000000.000900"]) : channelHistory("C0FAKECHAN1", count: 1)(r)
    }
    let send = SecStub(posted)
    defer { send.done() }
    let sealed = try outbox.seal(channel: "C0FAKECHAN1", threadTs: "1700000000.000100", text: "the decided text")

    // Never verified: nothing cached, no request made for it.
    let unverified = WebAPIPoster(api: send.api(), paths: root.paths, directory: SlackDirectory(api: send.api()), approverUserId: OWNER)
    await #expect(throws: BotError("Slack 토큰의 사용자를 확인하지 않아 보내지 않았어요 (auth.test)")) { try await unverified.post(sealed, verifyOnly: false) }
    // Verified as someone else.
    let otherAuth = SecStub(channelHistory("C0FAKECHAN1", count: 1, authUser: "U0FAKEOTHER"))
    defer { otherAuth.done() }
    let otherDir = SlackDirectory(api: otherAuth.api())
    _ = try await otherDir.authInfo()
    let wrong = WebAPIPoster(api: send.api(), paths: root.paths, directory: otherDir, approverUserId: OWNER)
    await #expect(throws: BotError("Slack 토큰의 사용자(U0FAKEOTHER)가 APPROVER_USER_ID(\(OWNER))와 달라 보내지 않았어요")) {
      try await wrong.post(sealed, verifyOnly: false)
    }
    #expect(send.seen.isEmpty, "no auth.test, no chat.postMessage")
    #expect(outbox.hasUnused(channel: "C0FAKECHAN1", threadTs: "1700000000.000100", text: "the decided text"), "the entry was not consumed")

    // Through the transport: verified at boot, so it posts.
    let (_, poster) = try await WebAPITransport.make(
      paths: root.paths, env: root.env(["SLACK_USER_TOKEN": TOKEN]), approverUserId: OWNER, session: URLSessionBox(send.session))
    #expect(try await poster.post(sealed, verifyOnly: false) == "1700000000.000900")
    #expect(send.seen.map(\.method) == ["auth.test", "chat.postMessage"])
  }

  // L3
  @Test("429s: one call waits at most 90 s in all; a Retry-After past what is left fails at once as ratelimited")
  func totalWaitCapped() async throws {
    let script = OSAllocatedUnfairLock<[String]>(initialState: [])
    func rig(_ retryAfters: [String]) -> (SecStub, SecWaits) {
      script.withLock { $0 = retryAfters }
      let waits = SecWaits()
      let stub = SecStub { _ in
        guard let next = script.withLock({ s -> String? in s.isEmpty ? nil : s.removeFirst() }) else {
          return .ok(["message": ["reactions": []]])
        }
        return StubAnswer(status: 429, headers: ["Retry-After": next], body: ["ok": false, "error": "ratelimited"])
      }
      return (stub, waits)
    }
    // 60 + 60 > 90: the second wait is refused, the call fails after one sleep.
    var (stub, waits) = rig(["60", "60"])
    await #expect(throws: SlackWebAPI.APIError(method: "reactions.get", error: "ratelimited")) {
      try await WebAPIReader(api: stub.api(sleep: waits.sleep)).reactions(channel: "C0FAKECHAN1", ts: "1700000000.000100")
    }
    #expect(waits.all == [.seconds(60)] && stub.seen.count == 2)
    stub.done()
    // 300 s at once: no wait at all.
    (stub, waits) = rig(["300"])
    await #expect(throws: SlackWebAPI.APIError(method: "reactions.get", error: "ratelimited")) {
      try await WebAPIReader(api: stub.api(sleep: waits.sleep)).reactions(channel: "C0FAKECHAN1", ts: "1700000000.000100")
    }
    #expect(waits.all.isEmpty && stub.seen.count == 1)
    stub.done()
    // 30 + 30 + 30 = 90: still within, then the answer.
    (stub, waits) = rig(["30", "30", "30"])
    #expect(try await WebAPIReader(api: stub.api(sleep: waits.sleep)).reactions(channel: "C0FAKECHAN1", ts: "1700000000.000100") == [])
    #expect(waits.all == [.seconds(30), .seconds(30), .seconds(30)] && stub.seen.count == 4)
    stub.done()
    #expect(SlackWebAPI.maxTotalWait == 90)
  }
}
