import Foundation

// outbox.ts: every message the core decides to post is recorded in state/outbox.json. The send guard lets a send
// through ONLY if channel, thread and text match an unused entry exactly — so even a model fooled by text inside Slack
// cannot post anything else. Entries keep the TS fields {channel, threadTs, sha, createdAt, used}; the file is
// rewritten byte for byte as TS rewrites it (unknown fields and expired entries included, until the next seal).

/// A text the core decided to post, sealed into the outbox. ONLY `Outbox.seal` creates one (the initializer is internal
/// to SlackMeKit); posters never seal (SEAMS L4), they post what they are given.
public struct SealedPost: Sendable, Equatable {
  public let channel: String
  /// "" = a top-level message (a DM).
  public let threadTs: String
  public let text: String
  /// `Outbox.digest(text)`: sha256 of the trimmed text.
  public let sha: String
  /// When it was sealed (ms).
  public let sealedAt: Int

  init(channel: String, threadTs: String, text: String, sha: String, sealedAt: Int) {
    self.channel = channel
    self.threadTs = threadTs
    self.text = text
    self.sha = sha
    self.sealedAt = sealedAt
  }
}

/// state/outbox.json (outbox.ts): seal before a post, consume in the send guard.
public struct Outbox: Sendable {
  /// An entry can be consumed for 30 minutes.
  public static let ttlMs = 30 * 60_000
  /// seal keeps the last 200 entries.
  public static let maxEntries = 200
  /// consume's verdict when nothing matches.
  public static let notInOutbox = "outbox에 없는 메시지입니다 (CLI가 만든 텍스트를 그대로, 같은 채널·스레드로만 보낼 수 있음)"

  public let store: JsonStore
  private let clock: any Clock

  public init(stateDir: String, clock: any Clock = SystemClock()) {
    store = JsonStore("outbox.json", dir: stateDir) { [] }
    self.clock = clock
  }

  /// sha256 hex of the trimmed text (outbox.ts digest; JS trim).
  public static func digest(_ text: String) -> String { sha256Hex(jsTrim(text)) }

  /// outbox.ts enqueue: drops used and expired entries, appends this one, keeps the last 200 — and returns the post to
  /// hand to `SlackPoster.post`. Throws when the file cannot be written (or holds something TS could not filter).
  public func seal(channel: String, threadTs: String, text: String) throws -> SealedPost {
    let sha = Self.digest(text)
    var sealedAt = 0
    try store.update { v in
      let list = try Self.list(v, "filter")
      let now = clock.nowMs()
      sealedAt = now
      // list.filter((e) => !e.used && now - e.createdAt < TTL_MS)
      var keep: [JSONValue] = []
      for e in list {
        if jsTruthy(try Self.get(e, "used")) { continue }
        if Self.fresh(try Self.get(e, "createdAt"), now: now) { keep.append(e) }
      }
      keep.append(["channel": .string(channel), "threadTs": .string(threadTs), "sha": .string(sha), "createdAt": .number(Double(now)), "used": false])
      v = .array(Array(keep.suffix(Self.maxEntries)))
    }
    return SealedPost(channel: channel, threadTs: threadTs, text: text, sha: sha, sealedAt: sealedAt)
  }

  /// outbox.ts consume: marks the first unused, unexpired entry with this channel, thread and text used. nil = allowed,
  /// else the reason to block. A nil `threadTs` (JS undefined) matches only entries without one. The file is rewritten
  /// either way, as in TS.
  public func consume(channel: String, threadTs: String?, text: String) throws -> String? {
    var verdict: String? = Self.notInOutbox
    try store.update { v in
      var list = try Self.list(v, "find")
      let now = clock.nowMs()
      let sha = Self.digest(text)
      // list.find((e) => !e.used && now - e.createdAt < TTL_MS && e.channel === channel && e.threadTs === threadTs
      //   && e.sha === sha), then hit.used = true
      for (i, e) in list.enumerated() {
        if jsTruthy(try Self.get(e, "used")) { continue }
        if !Self.fresh(try Self.get(e, "createdAt"), now: now) { continue }
        guard case var .object(hit) = e, Self.same(hit["channel"], channel), Self.same(hit["threadTs"], threadTs), Self.same(hit["sha"], sha)
        else { continue }
        hit["used"] = true
        list[i] = .object(hit)
        verdict = nil
        break
      }
      v = .array(list)
    }
    return verdict
  }

  /// The send guard's verify mode (SEND_GUARD_VERIFY): an unused entry with this channel, thread and text exists.
  /// Consumes nothing and, as send-guard.ts, ignores the 30-minute expiry.
  public func hasUnused(channel: String, threadTs: String?, text: String) -> Bool {
    let sha = Self.digest(text)
    return (store.read().arrayValue ?? []).contains { e in
      guard case let .object(o) = e else { return false }
      return !jsTruthy(o["used"]) && Self.same(o["channel"], channel) && Self.same(o["threadTs"], threadTs) && Self.same(o["sha"], sha)
    }
  }

  // MARK: JS semantics of the TS callbacks

  /// The stored value as the list TS calls `.filter` / `.find` on; anything else throws V8's TypeError.
  private static func list(_ v: JSONValue, _ method: String) throws -> [JSONValue] {
    switch v {
    case let .array(a): return a
    case .null: throw BotError("Cannot read properties of null (reading '\(method)')", name: "TypeError")
    default: throw BotError("list.\(method) is not a function", name: "TypeError")
    }
  }

  /// `e.<key>`: a field of an object, undefined (nil) on other values, V8's TypeError on null.
  private static func get(_ e: JSONValue, _ key: String) throws -> JSONValue? {
    switch e {
    case let .object(o): return o[key]
    case .null: throw BotError("Cannot read properties of null (reading '\(key)')", name: "TypeError")
    default: return nil
    }
  }

  /// `now - e.createdAt < TTL_MS` (ToNumber; NaN is never fresh).
  private static func fresh(_ createdAt: JSONValue?, now: Int) -> Bool { Double(now) - jsToNumber(createdAt) < Double(ttlMs) }

  /// `field === value`: a string with the same code units; undefined only equals undefined.
  private static func same(_ field: JSONValue?, _ value: String?) -> Bool {
    switch (field, value) {
    case (nil, nil): return true
    case let (.string(a)?, b?): return jsStrictEquals(a, b)
    default: return false
    }
  }
}
