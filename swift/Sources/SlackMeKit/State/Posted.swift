import Foundation
import os

// posted.ts: the bot's own Slack posts, recognised without a visible marker (posts no longer start with the 🤖 prefix).
//
// Every post appends one line to state/posted.jsonl (O_APPEND: safe across processes): its ts when the send returned
// one, and a fingerprint of its text for when it did not. Reads come back through a model that retypes the text, so an
// invisible marker would not survive; the fingerprint keeps letters and digits only, which does. Posts from before the
// change still carry the old prefix and are recognised by it.
//
// This is the loop guard (never answer or learn from our own posts), so it errs towards "ours".

/// The message fields the loop guard looks at (posted.ts isOwnPost's `m`).
public struct PostedMessage: Sendable, Equatable {
  public var text: String
  public var ts: String?
  public var channel: String?
  public var user: String?

  public init(text: String, ts: String? = nil, channel: String? = nil, user: String? = nil) {
    self.text = text
    self.ts = ts
    self.channel = channel
    self.user = user
  }
}

/// state/posted.jsonl: lines `{"at","channel","ts"?,"fp"}`. The index is cached by the file's mtime:size (behind a
/// lock, so any context may ask); one instance can be shared.
public final class PostedLog: Sendable {
  /// Entries older than this are ignored and dropped at compaction.
  static let keepMs = 60 * 24 * 3_600_000
  /// A text match counts only near the post's time: a week, or a day for short lines ("넵확인해볼게요"). The ts match
  /// has no such limit.
  static let minFp = 12
  static let nearMs = 24 * 3_600_000
  static let weekMs = 7 * nearMs
  /// Past this size, remember() rewrites the file with the last 60 days only.
  static let compactBytes = 1_000_000

  public let stateDir: String
  public let file: String
  private let clock: any Clock
  private let cache = OSAllocatedUnfairLock<Index?>(initialState: nil)

  /// ts by channel (a ts is unique only within its channel), ts alone for callers that don't know the channel.
  struct Index: Sendable {
    var stamp: String
    var ts: Set<JSKey> = []
    var tsAny: Set<JSKey> = []
    var fp: [JSKey: [Double]] = [:]
  }

  public init(stateDir: String, clock: any Clock = SystemClock()) {
    self.stateDir = stateDir
    file = JSPath.join(stateDir, "posted.jsonl")
    self.clock = clock
  }

  // MARK: text

  private static let quoteSpace = JSRegex(#"^[\s>]+"#)
  private static let emphasis = JSRegex(#"^[*_~]+"#)
  private static let robotPrefix = JSRegex(#"^[\s>]*(:robot_face:|🤖)\s*"#, "u")
  private static let labelledLink = JSRegex(#"<(?:https?|mailto):[^|>]*\|([^>]*)>"#, "g")
  private static let token = JSRegex(#"<[@#!][^>]*>"#, "g")
  private static let emojiCode = JSRegex(#":[a-z0-9_+'-]+:"#, "g")
  private static let notLetterOrDigit = JSRegex(#"[^\p{L}\p{N}]+"#, "gu")

  /// The marker every post used to carry. Quotes and formatting may prefix it, and :robot_face: may come back as 🤖.
  public static func hasLegacyMarker(_ text: String) -> Bool {
    let head = emphasis.replace(quoteSpace.replace(text, with: ""), with: "")
    return jsStartsWith(head, ":robot_face:") || jsStartsWith(head, "🤖")
  }

  /// Letters and digits only, lower-cased, from the start: survives links, mentions, emoji and markup being retyped.
  public static func fingerprint(_ text: String) -> String {
    var s = robotPrefix.replace(text, with: "")
    s = labelledLink.replace(s, with: "$1")
    s = token.replace(s, with: " ")
    s = emojiCode.replace(s, with: " ")
    s = jsToLowerCase(jsNormalizeNFC(s))
    return jsSlice(notLetterOrDigit.replace(s, with: ""), 0, 80)
  }

  // MARK: the file

  /// The index for the file as it is now (rememberPost changes mtime and size, so the next read sees the new line).
  private func load() -> Index {
    guard let st = try? FS.stat(file) else { return Index(stamp: "") }
    let stamp = "\(jsNumberToString(st.mtimeMs)):\(st.size)"
    if let hit = cache.withLock({ $0 }), hit.stamp == stamp { return hit }
    let idx = build(stamp)
    cache.withLock { $0 = idx }
    return idx
  }

  private func build(_ stamp: String) -> Index {
    var idx = Index(stamp: stamp)
    guard let text = try? FS.readText(file) else { return idx }
    let cutoff = Double(clock.nowMs() - Self.keepMs)
    for line in jsSplit(text, "\n") where !line.isEmpty {
      // A torn line, or one that is not an object (`null.at` throws in TS; other values add nothing): skipped.
      guard let v = try? JSONParser.parse(line), case let .object(e) = v else { continue }
      if jsToNumber(e["at"]) < cutoff { continue }
      if jsTruthy(e["ts"]) {
        idx.ts.insert(JSKey("\(jsToString(e["channel"])):\(jsToString(e["ts"]))"))
        if case let .string(t)? = e["ts"] { idx.tsAny.insert(JSKey(t)) }  // a Set of values: only a string ts can match
      }
      if jsTruthy(e["fp"]) {
        idx.fp[JSKey("\(jsToString(e["channel"])):\(jsToString(e["fp"]))"), default: []].append(jsToNumber(e["at"]))
      }
    }
    return idx
  }

  /// Called just BEFORE every send with no ts (a send can land on Slack yet fail to return its ts), and again after it
  /// with the ts when one came back. Never throws: a failure is logged (without the record this post would look like
  /// the owner's own message).
  public func remember(channel: String, ts: String?, text: String) {
    var e = JSObject()
    e["at"] = .number(Double(clock.nowMs()))
    e["channel"] = .string(channel)
    if let ts, !ts.isEmpty { e["ts"] = .string(ts) }
    e["fp"] = .string(Self.fingerprint(text))
    do {
      try StateFile.locked(file) {
        try FS.mkdirp(stateDir, mode: 0o700)
        try FS.appendFile(file, JSONWriter.stringify(.object(e)) + "\n", mode: 0o600)
        try compactSometimes()
      }
    } catch {
      Log.write("posted", "기록 실패 (\(channel)): \(jsSlice(jsMessage(error), 0, 160))")
    }
  }

  /// Keeps the file small: past 1 MB, rewrite it with the last 60 days only (lines kept byte for byte).
  private func compactSometimes() throws {
    let st = try FS.stat(file)
    if st.size < Self.compactBytes { return }
    let cutoff = Double(clock.nowMs() - Self.keepMs)
    let keep = jsSplit(try FS.readText(file), "\n").filter { l in
      guard !l.isEmpty, let v = try? JSONParser.parse(l), case let .object(e) = v else { return false }
      return jsToNumber(e["at"]) >= cutoff
    }
    try StateFile.writeAtomic(file, keep.isEmpty ? "" : keep.joined(separator: "\n") + "\n")
  }

  // MARK: the loop guard

  /// One of THIS bot's own posts: from the owner's account (the bot posts as him), it carries the 🤖 marker, or its ts
  /// was recorded, or its text matches a post recorded in that channel around that time. A marked post from anyone
  /// else is another person's SlackMe (shared installs mark their posts): not ours — see isBotPost.
  public func isOwnPost(_ m: PostedMessage, ownerId: String? = nil) -> Bool {
    let owner = ownerId ?? ""
    let user = m.user ?? ""
    if Self.hasLegacyMarker(m.text) { return owner.isEmpty || user.isEmpty || jsStrictEquals(user, owner) }
    if !owner.isEmpty && !user.isEmpty && !jsStrictEquals(user, owner) { return false }
    let idx = load()
    let ts = m.ts ?? ""
    let channel = m.channel ?? ""
    if !ts.isEmpty && (channel.isEmpty ? idx.tsAny.contains(JSKey(ts)) : idx.ts.contains(JSKey("\(channel):\(ts)"))) { return true }
    if channel.isEmpty { return false }
    let f = Self.fingerprint(m.text)
    if f.isEmpty { return false }
    guard let times = idx.fp[JSKey("\(channel):\(f)")] else { return false }
    let at = ts.isEmpty ? Double(clock.nowMs()) : jsNumber(ts) * 1000
    let window = Double(jsLength(f) >= Self.minFp ? Self.weekMs : Self.nearMs)
    return times.contains { abs($0 - at) < window }
  }

  /// Any SlackMe bot's post — ours, or a marked one from another person's install. Never answered, never team
  /// knowledge.
  public func isBotPost(_ m: PostedMessage, ownerId: String? = nil) -> Bool {
    Self.hasLegacyMarker(m.text) || isOwnPost(m, ownerId: ownerId)
  }
}
