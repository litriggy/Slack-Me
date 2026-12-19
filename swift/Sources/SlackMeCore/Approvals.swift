// approvals.ts: approval-gated actions in state/approvals.json. The approver's reaction on the bot's request message
// runs an action; the reject reaction or the deadline cancels it. Generic: the action belongs to a pack; this store only
// records, claims, finishes and expires. The app reads the records (`summary`, `amount` are display-ready).
//
// The file is changed like TS changes it: read whole, the one record mutated in place (new keys appended, unknown keys
// kept), written back with JSON.stringify(v, null, 2) — so the TS bot reads what Swift writes (rollback). Swift adds
// `key` (the action key at creation) so "the same request twice" is found without asking the pack again; records
// without one (TS-written) fall back to the key function. Use from @BotActor only (no interleaving, as in TS).
import Foundation
import SlackMeKit

/// What a new approval records (approvals.ts `Omit<Approval, "id" | "createdAt" | "expiresAt" | "status">`).
public struct ApprovalDraft: Sendable, Equatable {
  public var intent: JSObject
  public var summary: String?
  public var amount: String?
  public var channel: String
  public var threadTs: String
  public var requestMsgTs: String
  public var approvalMsgTs: String
  public var requester: String
  public init(intent: JSObject, summary: String? = nil, amount: String? = nil, channel: String, threadTs: String, requestMsgTs: String, approvalMsgTs: String = "", requester: String) {
    self.intent = intent
    self.summary = summary
    self.amount = amount
    self.channel = channel
    self.threadTs = threadTs
    self.requestMsgTs = requestMsgTs
    self.approvalMsgTs = approvalMsgTs
    self.requester = requester
  }
}

/// claimForExecution's outcome (TS: the record | "expired" | null).
public enum ApprovalClaim: Sendable, Equatable {
  /// This caller won the claim: the record, now `executing`.
  case claimed(Approval)
  /// It was past its deadline: marked expired, refused.
  case expired
}

public struct Approvals: Sendable {
  public let store: JsonStore
  /// How long a request stays open (packs' approvalControls ttlMin × 60,000).
  public let ttlMs: Double
  private let clock: any Clock
  private let key: @Sendable (JSONValue) async throws -> String
  private let newId: @Sendable () -> String

  /// `new Approvals(ttlMs, name, dir, key)`; `key` makes equal actions equal (default stableKey; Core passes the
  /// pack's actionKey through PackActions.key). `newId`: `randomUUID().slice(0, 8)` (lower-case hex).
  public init(
    ttlMs: Double, name: String = "approvals.json", dir: String, clock: any Clock = SystemClock(),
    key: @escaping @Sendable (JSONValue) async throws -> String = { stableKey($0) },
    newId: @escaping @Sendable () -> String = { String(UUID().uuidString.lowercased().prefix(8)) }
  ) {
    store = JsonStore(name, dir: dir) { ["approvals": [], "spent": [:]] }
    self.ttlMs = ttlMs
    self.clock = clock
    self.key = key
    self.newId = newId
  }

  // MARK: raw file access

  private func records(_ d: JSONValue) -> [JSONValue] { d["approvals"]?.arrayValue ?? [] }

  private func withRecords(_ fn: (inout [JSONValue]) throws -> Void) throws {
    try store.update { d in
      var o = d.objectValue ?? JSObject()
      var list = o["approvals"]?.arrayValue ?? []
      try fn(&list)
      o["approvals"] = .array(list)
      d = .object(o)
    }
  }

  /// Mutates the first record with this id (TS `d.approvals.find((x) => x.id === id)`); the closure says whether it
  /// changed anything worth writing (TS writes either way: so do we).
  private func mutate(_ id: String, _ fn: (inout JSObject) -> Void) throws {
    try withRecords { list in
      guard let i = list.firstIndex(where: { $0["id"] == .string(id) }), case var .object(o) = list[i] else { return }
      fn(&o)
      list[i] = .object(o)
    }
  }

  // MARK: approvals.ts

  /// create: the draft + id, createdAt, expiresAt, status "pending" (+ key), keeping the last 500 records.
  public func create(_ draft: ApprovalDraft) async throws -> Approval {
    let k = try? await key(.object(draft.intent))
    let createdAt = Double(clock.nowMs())
    let rec = Approval(
      id: newId(), intent: draft.intent, summary: draft.summary, amount: draft.amount, channel: draft.channel, threadTs: draft.threadTs,
      requestMsgTs: draft.requestMsgTs, approvalMsgTs: draft.approvalMsgTs, requester: draft.requester, createdAt: createdAt,
      expiresAt: createdAt + ttlMs, status: .pending, key: k)
    try withRecords { list in
      list.append(rec.json)
      list = Array(list.suffix(500))
    }
    return rec
  }

  /// bindMessage: the approval prompt's ts, once, while pending.
  public func bindMessage(_ id: String, approvalMsgTs: String) throws -> Bool {
    var ok = false
    try mutate(id) { a in
      if a["status"] == .string("pending") && !jsTruthy(a["approvalMsgTs"]) {
        a["approvalMsgTs"] = .string(approvalMsgTs)
        ok = true
      }
    }
    return ok
  }

  /// Pending and bound to a prompt message (reactions can decide them).
  public func pending() -> [Approval] {
    records(store.read()).filter { $0["status"] == .string("pending") && jsTruthy($0["approvalMsgTs"]) }.map(Approval.init(json:))
  }

  /// Swift only: records still `executing` (at boot: cut off mid-run, reported, never re-run).
  public func executing() -> [Approval] {
    records(store.read()).filter { $0["status"] == .string("executing") }.map(Approval.init(json:))
  }

  public func get(_ id: String) -> Approval? {
    records(store.read()).first { $0["id"] == .string(id) }.map(Approval.init(json:))
  }

  public func byApprovalMsg(channel: String, ts: String) -> Approval? {
    records(store.read()).first { $0["channel"] == .string(channel) && $0["approvalMsgTs"] == .string(ts) }.map(Approval.init(json:))
  }

  /// Atomically moves pending → executing. Only the caller that won the claim gets the record, so a duplicated
  /// reaction can never run twice. Past the deadline it is marked expired and refused. nil: not pending.
  public func claimForExecution(_ id: String, now: Int? = nil) throws -> ApprovalClaim? {
    let t = Double(now ?? clock.nowMs())
    var out: ApprovalClaim?
    try mutate(id) { a in
      guard a["status"] == .string("pending") else { return }
      if t - jsToNumber(a["createdAt"]) > ttlMs {
        a["status"] = "expired"
        out = .expired
        return
      }
      a["status"] = "executing"
      out = .claimed(Approval(json: .object(a)))
    }
    return out
  }

  public func reject(_ id: String) throws -> Bool {
    var ok = false
    try mutate(id) { a in
      if a["status"] == .string("pending") {
        a["status"] = "rejected"
        ok = true
      }
    }
    return ok
  }

  /// recentSame: the same action already done or running in this thread within `withinMs`, compared through the key
  /// (the stored one, else the key function: TS-written records have none). The match is read again before it is
  /// returned (the key function may suspend).
  public func recentSame(_ intent: JSObject, threadTs: String, withinMs: Double = 30 * 60_000, now: Int? = nil) async throws -> Approval? {
    let t = Double(now ?? clock.nowMs())
    let want = try await key(.object(intent))
    let candidates = records(store.read()).map(Approval.init(json:)).filter { a in
      jsStrictEquals(a.threadTs, threadTs) && t - a.createdAt < withinMs && (a.status == .done || a.status == .executing)
    }
    for a in candidates {
      let k: String
      if let stored = a.key { k = stored } else { k = try await key(.object(a.intent)) }
      if jsStrictEquals(k, want) { return get(a.id) ?? a }
    }
    return nil
  }

  public func finish(_ id: String, status: ActionRun.Status, result: String) throws {
    try mutate(id) { a in
      a["status"] = .string(status.rawValue)
      a["result"] = .string(result)
    }
  }

  /// Wave 2 (review M3): an execute cut off mid-run — its outcome unknown — is finished as failed (never re-run) and
  /// marked `unknownSince` until a late reply settles it (`late`). A field TS ignores.
  public func finishUnknown(_ id: String, result: String, at: Int) throws {
    try mutate(id) { a in
      a["status"] = "failed"
      a["result"] = .string(result)
      a["unknownSince"] = .number(Double(at))
    }
  }

  /// The approvals whose execute outcome is still unknown (marked since `since`, no late reply), oldest first.
  public func unknownOutcomes(since: Int) -> [Approval] {
    records(store.read()).filter { r in
      guard case let .number(at)? = r["unknownSince"] else { return false }
      return at >= Double(since) && r["late"] == nil
    }.map(Approval.init(json:))
  }

  /// Wave 2 (review M3): a timed-out execute's reply that came after all. The record keeps its status (finished as
  /// interrupted) and gets `late` = {at, ok, spent?, text}: what the pack said (a field TS ignores).
  public func noteLate(_ id: String, ok: Bool, spent: String?, text: String, at: Int) throws {
    try mutate(id) { a in
      var late: JSObject = ["at": .number(Double(at)), "ok": .bool(ok)]
      if let spent { late["spent"] = .string(spent) }
      late["text"] = .string(jsSlice(text, 0, 500))
      a["late"] = .object(late)
    }
  }

  /// spentToday(day) as a decimal string (TS: a bigint).
  public func spentToday(_ day: String) throws -> String {
    let v = store.read()["spent"]?[day]
    return try JSBigInt(parsing: v.map { jsToString($0) } ?? "0").description
  }

  /// addSpent: `spent[day] += amount` (decimal strings, the pack's smallest unit).
  public func addSpent(_ day: String, _ amount: String) throws {
    try store.update { d in
      var o = d.objectValue ?? JSObject()
      var spent = o["spent"]?.objectValue ?? JSObject()
      let cur = spent[day].map { jsToString($0) } ?? "0"
      spent[day] = .string(try jsBigIntAdd(cur, amount))
      o["spent"] = .object(spent)
      d = .object(o)
    }
  }

  /// utcDay: the day a daily cap counts in (UTC).
  public static func utcDay(_ ms: Int) -> String { jsUTCDay(ms) }
}
