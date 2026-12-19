import Foundation

// activity.ts: state/activity.jsonl — what the bot did, one JSON object per line, for the SlackMe menu bar app.
//   post    every Slack message it sent (text included: it is already in Slack)
//   answer  every message it handled and the outcome (the question text only when it answered or refused it)
//   review  PR review milestones (queued, finished, posted to GitHub …)
//   action  pack actions run through the approval flow
//   boot    the poller started (the owner's id + name, so the viewer can show <@owner> as a name)
// Local only (mode 600, in the 700 state dir), rotated to activity.1.jsonl past ~4 MB. Best effort: never throws.

public enum ActivityKind: String, Sendable, CaseIterable {
  case post, answer, review, action, boot
}

/// One activity line (activity.ts ActivityEvent): the TS field names and JSON types, nil fields left out.
public struct ActivityEvent: Sendable, Equatable {
  public var kind: ActivityKind
  public var channel: String?
  /// A top-level post's "" is stored as absent (links never get an empty thread_ts).
  public var threadTs: String?
  /// The posted message's ts (post) or the handled message's ts (answer); "" is stored as absent.
  public var ts: String?
  public var status: String?
  /// The trigger reason (answer).
  public var reason: String?
  /// quick | deep (answer).
  public var route: String?
  public var model: String?
  /// Display name of who asked.
  public var requester: String?
  /// Their Slack user id (lets the viewer turn <@U…> mentions into names).
  public var user: String?
  /// What was sent (post) / what was asked (answer, only when answered or refused); cut to 4000 UTF-16 units.
  public var text: String?
  public var note: String?
  public var repo: String?
  public var number: Int?
  public var url: String?
  public var shadow: Bool?
  /// answer: ms from the question's Slack ts to this answer's first post / to all posts sent.
  public var firstMs: Double?
  public var doneMs: Double?
  /// answer: what the answering model run reported.
  public var costUsd: Double?
  /// Fields beyond these (e.g. `backfill`), written after them; a known field always wins.
  public var extra: JSObject

  public init(
    kind: ActivityKind, channel: String? = nil, threadTs: String? = nil, ts: String? = nil, status: String? = nil, reason: String? = nil,
    route: String? = nil, model: String? = nil, requester: String? = nil, user: String? = nil, text: String? = nil, note: String? = nil,
    repo: String? = nil, number: Int? = nil, url: String? = nil, shadow: Bool? = nil, firstMs: Double? = nil, doneMs: Double? = nil,
    costUsd: Double? = nil, extra: JSObject = JSObject()
  ) {
    self.kind = kind
    self.channel = channel
    self.threadTs = threadTs
    self.ts = ts
    self.status = status
    self.reason = reason
    self.route = route
    self.model = model
    self.requester = requester
    self.user = user
    self.text = text
    self.note = note
    self.repo = repo
    self.number = number
    self.url = url
    self.shadow = shadow
    self.firstMs = firstMs
    self.doneMs = doneMs
    self.costUsd = costUsd
    self.extra = extra
  }

  /// The line activity.ts writes: `{t, ...e, threadTs: e.threadTs || undefined, ts: e.ts || undefined,
  /// text: e.text?.slice(0, 4000)}`. Keys in the ActivityEvent field order (the viewer reads them by name).
  public func line(t: String) -> JSONValue {
    var w = RecordWriter()
    w.put("t", t)
    w.put("kind", kind.rawValue)
    w.put("channel", channel)
    w.put("threadTs", threadTs.flatMap { $0.isEmpty ? nil : $0 })
    w.put("ts", ts.flatMap { $0.isEmpty ? nil : $0 })
    w.put("status", status)
    w.put("reason", reason)
    w.put("route", route)
    w.put("model", model)
    w.put("requester", requester)
    w.put("user", user)
    w.put("text", text.map { jsSlice($0, 0, 4000) })
    w.put("note", note)
    w.put("repo", repo)
    w.put("number", number)
    w.put("url", url)
    w.put("shadow", shadow)
    w.put("firstMs", firstMs)
    w.put("doneMs", doneMs)
    w.put("costUsd", costUsd)
    w.merge(extra)
    return w.json
  }
}

/// state/activity.jsonl (activity.ts `activity(e)`).
public struct ActivityLog: Sendable {
  /// Past this size the file is renamed to activity.1.jsonl before the next line.
  public static let maxBytes = 4 * 1024 * 1024

  public let stateDir: String
  public let file: String
  /// The previous file after a rotation.
  public let rotated: String
  private let clock: any Clock

  public init(stateDir: String, clock: any Clock = SystemClock()) {
    self.stateDir = stateDir
    file = JSPath.join(stateDir, "activity.jsonl")
    rotated = JSPath.join(stateDir, "activity.1.jsonl")
    self.clock = clock
  }

  /// Appends one line (O_APPEND, mode 600 on creation). Best effort: a failure never breaks the bot.
  public func record(_ e: ActivityEvent) {
    do {
      try StateFile.locked(file) {
        try FS.mkdirp(stateDir, mode: 0o700)
        if FS.exists(file), try FS.stat(file).size > Self.maxBytes { try FS.rename(file, rotated) }
        try FS.appendFile(file, JSONWriter.stringify(e.line(t: clock.isoNow())) + "\n", mode: 0o600)
      }
    } catch {
      // the activity log is best effort: never break the bot over it
    }
  }
}
