// Slack Web API poster (plan §4 (b)): chat.postMessage as the owner (user token) with markdown_text (≤ 12,000 chars)
// and thread_ts; never reply_broadcast. The exact-match guarantee is applied IN-PROCESS: right before the HTTP call,
// SendPolicy.checkPost runs on the exact SealedPost bytes against the config re-read from disk (as the send-guard hook
// re-reads it per call) and consumes the outbox entry, once. When Slack splits a long markdown message, every extra
// part's ts is recorded in posted.jsonl so the loop guard knows them as ours. Never seals (SEAMS L4). Nothing is sent
// unless the token's user — auth.test as the transport verified it at boot — is the approver (plan §4 onboarding).
import SlackMeGuards
import SlackMeKit

public struct WebAPIPoster: SlackPoster {
  /// chat.postMessage markdown_text limit.
  public static let maxMarkdown = 12_000

  public let api: SlackWebAPI
  public let paths: Paths
  /// APPROVER_USER_ID: the only user this poster posts as.
  public let approverUserId: String
  /// Where the token's verified user is cached (WebAPITransport.make fills it at boot).
  let directory: SlackDirectory
  let trigger: @Sendable () throws -> Config.Trigger
  let clock: any Clock

  /// `trigger` defaults to re-reading the config file on every post (a broken config blocks the post). Posts go out only
  /// once `directory` holds an auth.test answer whose user is `approverUserId` (WebAPITransport.make verifies it).
  public init(
    api: SlackWebAPI, paths: Paths, directory: SlackDirectory, approverUserId: String, clock: any Clock = SystemClock(),
    trigger: (@Sendable () throws -> Config.Trigger)? = nil
  ) {
    self.api = api
    self.paths = paths
    self.directory = directory
    self.approverUserId = approverUserId
    self.clock = clock
    let file = paths.configFile
    self.trigger = trigger ?? { try ConfigLoader.load(file: file).trigger }
  }

  public func post(_ p: SealedPost, verifyOnly: Bool) async throws -> String? {
    let outbox = Outbox(stateDir: paths.stateDir, clock: clock)
    if verifyOnly {
      // SEND_GUARD_VERIFY in-process: report whether the text matches, consume nothing, never send.
      let ok = outbox.hasUnused(channel: p.channel, threadTs: p.threadTs, text: p.text)
      try? FS.appendFile(paths.state("guard-verify.log"), "\(jsISOString(clock.nowMs())) \(ok ? "MATCH" : "MISMATCH") len=\(jsLength(p.text))\n")
      return nil
    }
    // Before anything is consumed or sent: the token must be the approver's own, as verified (no request here).
    guard let owner = await directory.cachedAuth?.userId else {
      throw BotError("Slack 토큰의 사용자를 확인하지 않아 보내지 않았어요 (auth.test)")
    }
    if approverUserId.isEmpty || !jsStrictEquals(owner, approverUserId) {
      throw BotError("Slack 토큰의 사용자(\(owner))가 APPROVER_USER_ID(\(approverUserId))와 달라 보내지 않았어요")
    }
    let n = jsLength(p.text)
    if n > Self.maxMarkdown { throw BotError("markdown_text는 \(Self.maxMarkdown)자까지예요 (\(n)자)") }
    let why: String?
    do {
      why = try SendPolicy.checkPost(p, trigger: try trigger(), outbox: outbox)
    } catch {
      throw BotError("send-guard: \(Guards.guardError(jsMessage(error)))")
    }
    if let why { throw BotError("send-guard: \(why)") }
    var body = JSObject()
    body["channel"] = .string(p.channel)
    body["markdown_text"] = .string(p.text)
    if !p.threadTs.isEmpty { body["thread_ts"] = .string(p.threadTs) }
    let r = try await api.call("chat.postMessage", json: .object(body))
    let ts = r["ts"]?.stringValue
    let posted = PostedLog(stateDir: paths.stateDir, clock: clock)
    for extra in (r["split_message_timestamps"]?.arrayValue ?? []).compactMap(\.stringValue) where !jsStrictEquals(extra, ts ?? "") {
      posted.remember(channel: p.channel, ts: extra, text: p.text)
    }
    return ts
  }
}

extension WebAPIPoster {
  /// reactions.add as the owner (needs the token's reactions:write scope; not tried on a live install yet). The same
  /// checks as a post: the token's verified user is the approver, then SendPolicy.checkReaction consumes the entry.
  public func react(_ r: SealedReaction) async throws {
    guard let owner = await directory.cachedAuth?.userId else {
      throw BotError("Slack 토큰의 사용자를 확인하지 않아 반응을 달지 않았어요 (auth.test)")
    }
    if approverUserId.isEmpty || !jsStrictEquals(owner, approverUserId) {
      throw BotError("Slack 토큰의 사용자(\(owner))가 APPROVER_USER_ID(\(approverUserId))와 달라 반응을 달지 않았어요")
    }
    let outbox = Outbox(stateDir: paths.stateDir, clock: clock)
    let why: String?
    do {
      why = try SendPolicy.checkReaction(r, trigger: try trigger(), outbox: outbox)
    } catch {
      throw BotError("send-guard: \(Guards.guardError(jsMessage(error)))")
    }
    if let why { throw BotError("send-guard: \(why)") }
    _ = try await api.call("reactions.add", json: ["channel": .string(r.channel), "timestamp": .string(r.ts), "name": .string(r.emoji)])
  }
}

/// The Web API transport from the bot's env (SLACK_USER_TOKEN).
public enum WebAPITransport {
  /// The composition root calls this once when cfg.backends.slack == .webapi (GuardSelfChecker then gets gate: nil — no
  /// connector, no connector canary). It checks the token's owner itself: auth.test's user must be `approverUserId`,
  /// else it throws and the bot does not start. The poster posts only as that verified user.
  public static func make(
    paths: Paths, env: BotEnv, approverUserId: String, session: URLSessionBox = .default
  ) async throws -> (reader: any SlackReader, poster: any SlackPoster) {
    let token = env.optional("SLACK_USER_TOKEN")
    if !jsStartsWith(token, "xoxp-") { throw BotError("SLACK_USER_TOKEN(xoxp-…)이 없습니다 (.env 확인)") }
    let api = SlackWebAPI(token: token, session: session.session)
    let directory = SlackDirectory(api: api)
    let reader = WebAPIReader(api: api, directory: directory)
    try await reader.verifyOwner(approverUserId: approverUserId)
    return (reader, WebAPIPoster(api: api, paths: paths, directory: directory, approverUserId: approverUserId))
  }
}

import Foundation

/// A URLSession to build the API with (tests pass one whose only protocol class is a stub).
public struct URLSessionBox: Sendable {
  public let session: URLSession
  public init(_ session: URLSession) { self.session = session }
  public static var `default`: URLSessionBox { URLSessionBox(URLSession(configuration: .ephemeral)) }
}
