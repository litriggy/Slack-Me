// Records the TS bot also reads and writes (state/approvals.json, state/reviews.json). Rollback-readable by TS: same
// field names and JSON types. Decoding is lenient like TS (`JSON.parse(...) as T`): a missing or mistyped field reads
// as its default instead of failing the whole file, and fields this code does not know are kept in `extra` and
// written back, so a Swift write never drops what TS (or a newer version) put there.

/// Lenient field access over a raw object.
public struct RecordReader {
  public let o: JSObject
  public init(_ v: JSONValue) { o = v.objectValue ?? JSObject() }
  public func string(_ k: String) -> String { o[k]?.stringValue ?? "" }
  public func optString(_ k: String) -> String? { o[k]?.stringValue }
  public func number(_ k: String) -> Double { o[k]?.numberValue ?? 0 }
  public func optNumber(_ k: String) -> Double? { o[k]?.numberValue }
  public func int(_ k: String) -> Int { o[k]?.numberValue.flatMap(Self.exactInt) ?? 0 }
  public func optInt(_ k: String) -> Int? { o[k]?.numberValue.flatMap(Self.exactInt) }
  /// Int(d) traps on NaN, ±∞ and values outside Int's range: a hand-edited state file must not crash-loop the bot.
  static func exactInt(_ d: Double) -> Int? { d.isFinite && d > -9.2e18 && d < 9.2e18 ? Int(d) : nil }
  public func bool(_ k: String) -> Bool { o[k]?.boolValue ?? false }
  public func optBool(_ k: String) -> Bool? { o[k]?.boolValue }
  public func strings(_ k: String) -> [String] { o[k]?.arrayValue?.compactMap(\.stringValue) ?? [] }
  public func optStrings(_ k: String) -> [String]? { o[k]?.arrayValue?.compactMap(\.stringValue) }
  /// Every key not in `known`, in order.
  public func extra(_ known: Set<String>) -> JSObject {
    var e = JSObject()
    for (k, v) in o where !known.contains(k) { e[k] = v }
    return e
  }
}

/// Builds a record object in field order, leaving nil fields out, then the preserved extras.
public struct RecordWriter {
  public private(set) var o = JSObject()
  public init() {}
  public mutating func put(_ k: String, _ v: String?) { if let v { o[k] = .string(v) } }
  public mutating func put(_ k: String, _ v: Double?) { if let v { o[k] = .number(v) } }
  public mutating func put(_ k: String, _ v: Int?) { if let v { o[k] = .number(Double(v)) } }
  public mutating func put(_ k: String, _ v: Bool?) { if let v { o[k] = .bool(v) } }
  public mutating func put(_ k: String, _ v: [String]?) { if let v { o[k] = .array(v.map { .string($0) }) } }
  public mutating func put(_ k: String, _ v: JSONValue?) { if let v { o[k] = v } }
  public mutating func merge(_ extra: JSObject) { for (k, v) in extra where o[k] == nil { o[k] = v } }
  public var json: JSONValue { .object(o) }
}

// MARK: approvals.json

public enum ApprovalStatus: String, Sendable, CaseIterable { case pending, executing, done, failed, rejected, expired }

/// One approval-gated action (approvals.ts Approval) + `key`: the action key at creation, so "the same request twice"
/// is found without asking the pack again (TS-written records have none: fall back to the pack's actionKey).
public struct Approval: Sendable, Equatable {
  public var id: String
  /// The action as its pack parsed it (field keeps its old name).
  public var intent: JSObject
  /// One display-ready line (absent on older records).
  public var summary: String?
  /// What it moves, display-ready ("30 TOKEN").
  public var amount: String?
  public var channel: String
  public var threadTs: String
  /// The requester's message.
  public var requestMsgTs: String
  /// The bot's approval prompt; reactions on THIS message count ("" until bound).
  public var approvalMsgTs: String
  public var requester: String
  public var createdAt: Double
  /// createdAt + the ttl, epoch ms (absent on older records).
  public var expiresAt: Double?
  public var status: ApprovalStatus
  public var result: String?
  /// Swift only: the action key at creation.
  public var key: String?
  public var extra: JSObject

  static let fields: Set<String> = [
    "id", "intent", "summary", "amount", "channel", "threadTs", "requestMsgTs", "approvalMsgTs", "requester", "createdAt",
    "expiresAt", "status", "result", "key",
  ]

  public init(
    id: String, intent: JSObject, summary: String? = nil, amount: String? = nil, channel: String, threadTs: String,
    requestMsgTs: String, approvalMsgTs: String, requester: String, createdAt: Double, expiresAt: Double? = nil,
    status: ApprovalStatus, result: String? = nil, key: String? = nil, extra: JSObject = JSObject()
  ) {
    self.id = id
    self.intent = intent
    self.summary = summary
    self.amount = amount
    self.channel = channel
    self.threadTs = threadTs
    self.requestMsgTs = requestMsgTs
    self.approvalMsgTs = approvalMsgTs
    self.requester = requester
    self.createdAt = createdAt
    self.expiresAt = expiresAt
    self.status = status
    self.result = result
    self.key = key
    self.extra = extra
  }

  public init(json: JSONValue) {
    let r = RecordReader(json)
    self.init(
      id: r.string("id"), intent: r.o["intent"]?.objectValue ?? JSObject(), summary: r.optString("summary"),
      amount: r.optString("amount"), channel: r.string("channel"), threadTs: r.string("threadTs"),
      requestMsgTs: r.string("requestMsgTs"), approvalMsgTs: r.string("approvalMsgTs"), requester: r.string("requester"),
      createdAt: r.number("createdAt"), expiresAt: r.optNumber("expiresAt"),
      status: ApprovalStatus(rawValue: r.string("status")) ?? .pending, result: r.optString("result"), key: r.optString("key"),
      extra: r.extra(Approval.fields))
  }

  /// In the order TS creates records: the request fields, then id, createdAt, expiresAt, status.
  public var json: JSONValue {
    var w = RecordWriter()
    w.put("intent", .object(intent))
    w.put("summary", summary)
    w.put("amount", amount)
    w.put("channel", channel)
    w.put("threadTs", threadTs)
    w.put("requestMsgTs", requestMsgTs)
    w.put("approvalMsgTs", approvalMsgTs)
    w.put("requester", requester)
    w.put("id", id)
    w.put("createdAt", createdAt)
    w.put("expiresAt", expiresAt)
    w.put("status", status.rawValue)
    w.put("result", result)
    w.put("key", key)
    w.merge(extra)
    return w.json
  }

  /// The parsed action, when its type is a string.
  public var action: ActionRecord? { ActionRecord(intent) }
}

// MARK: reviews.json

public enum ReviewStatus: String, Sendable, CaseIterable {
  case queued, running
  case awaitingApproval = "awaiting_approval"
  case posting, posted
  case notPosted = "not_posted"
  case failed, rejected, expired
}

/// review.ts PrInfo.
public struct PrInfo: Sendable, Equatable {
  public var title: String
  public var url: String
  public var author: String
  public var headSha: String
  /// The PR's base commit at review time (newer results only).
  public var baseSha: String?
  public var base: String
  public var additions: Int
  public var deletions: Int
  public var isDraft: Bool
  public var files: [String]
  public var extra: JSObject

  public init(title: String, url: String, author: String, headSha: String, baseSha: String? = nil, base: String, additions: Int, deletions: Int, isDraft: Bool, files: [String], extra: JSObject = JSObject()) {
    self.title = title
    self.url = url
    self.author = author
    self.headSha = headSha
    self.baseSha = baseSha
    self.base = base
    self.additions = additions
    self.deletions = deletions
    self.isDraft = isDraft
    self.files = files
    self.extra = extra
  }

  public init(json: JSONValue) {
    let r = RecordReader(json)
    self.init(
      title: r.string("title"), url: r.string("url"), author: r.string("author"), headSha: r.string("headSha"), baseSha: r.optString("baseSha"),
      base: r.string("base"), additions: r.int("additions"), deletions: r.int("deletions"), isDraft: r.bool("isDraft"), files: r.strings("files"),
      extra: r.extra(["title", "url", "author", "headSha", "baseSha", "base", "additions", "deletions", "isDraft", "files"]))
  }

  public var json: JSONValue {
    var w = RecordWriter()
    w.put("title", title)
    w.put("url", url)
    w.put("author", author)
    w.put("headSha", headSha)
    w.put("baseSha", baseSha)
    w.put("base", base)
    w.put("additions", additions)
    w.put("deletions", deletions)
    w.put("isDraft", isDraft)
    w.put("files", files)
    w.merge(extra)
    return w.json
  }
}

/// review.ts ReviewFinding.
public struct ReviewFinding: Sendable, Equatable {
  public var path: String
  public var line: Int?
  public var severity: Severity
  public var titleKo: String
  public var bodyEn: String
  public var whyKo: String
  /// Inside a diff hunk: GitHub accepts it as an inline comment.
  public var inline: Bool
  /// 2–6 steps from trigger to bad outcome (the site diagram).
  public var flowKo: [String]?
  public var fixKo: String?
  public var extra: JSObject

  public init(path: String, line: Int? = nil, severity: Severity, titleKo: String, bodyEn: String, whyKo: String, inline: Bool, flowKo: [String]? = nil, fixKo: String? = nil, extra: JSObject = JSObject()) {
    self.path = path
    self.line = line
    self.severity = severity
    self.titleKo = titleKo
    self.bodyEn = bodyEn
    self.whyKo = whyKo
    self.inline = inline
    self.flowKo = flowKo
    self.fixKo = fixKo
    self.extra = extra
  }

  public init(json: JSONValue) {
    let r = RecordReader(json)
    self.init(
      path: r.string("path"), line: r.optInt("line"), severity: Severity(rawValue: r.string("severity")) ?? .major, titleKo: r.string("titleKo"),
      bodyEn: r.string("bodyEn"), whyKo: r.string("whyKo"), inline: r.bool("inline"), flowKo: r.optStrings("flowKo"), fixKo: r.optString("fixKo"),
      extra: r.extra(["path", "line", "severity", "titleKo", "bodyEn", "whyKo", "inline", "flowKo", "fixKo"]))
  }

  public var json: JSONValue {
    var w = RecordWriter()
    w.put("path", path)
    w.put("line", line)
    w.put("severity", severity.rawValue)
    w.put("titleKo", titleKo)
    w.put("bodyEn", bodyEn)
    w.put("whyKo", whyKo)
    w.put("inline", inline)
    w.put("flowKo", flowKo)
    w.put("fixKo", fixKo)
    w.merge(extra)
    return w.json
  }
}

/// review.ts ReviewResult.
public struct ReviewResult: Sendable, Equatable {
  public struct Dropped: Sendable, Equatable {
    public var titleKo: String
    public var reasonKo: String
    /// Real and still in this diff, but already commented (still blocks an approval).
    public var alreadyRaised: Bool?
    /// Fields this build does not know (kept and written back: a newer or older writer's data survives).
    public var extra: JSObject
    public init(titleKo: String, reasonKo: String, alreadyRaised: Bool? = nil, extra: JSObject = JSObject()) {
      self.titleKo = titleKo
      self.reasonKo = reasonKo
      self.alreadyRaised = alreadyRaised
      self.extra = extra
    }
  }
  public struct Resolved: Sendable, Equatable {
    public var titleKo: String
    public var howKo: String
    public var extra: JSObject
    public init(titleKo: String, howKo: String, extra: JSObject = JSObject()) {
      self.titleKo = titleKo
      self.howKo = howKo
      self.extra = extra
    }
  }
  public struct Stats: Sendable, Equatable {
    public var agyOk: Bool
    /// Stage A did not run because agy is not installed (not a failure).
    public var agySkipped: Bool?
    public var agyCandidates: Int
    public var codeReviewOk: Bool
    public var truncated: Bool
    public var minutes: Double
    public var extra: JSObject
    public init(
      agyOk: Bool, agySkipped: Bool? = nil, agyCandidates: Int, codeReviewOk: Bool, truncated: Bool, minutes: Double, extra: JSObject = JSObject()
    ) {
      self.agyOk = agyOk
      self.agySkipped = agySkipped
      self.agyCandidates = agyCandidates
      self.codeReviewOk = codeReviewOk
      self.truncated = truncated
      self.minutes = minutes
      self.extra = extra
    }
  }

  public var pr: PrInfo
  public var summaryKo: String
  public var summaryEn: String
  public var findings: [ReviewFinding]
  public var dropped: [Dropped]
  /// Re-review: earlier issues this commit fixes.
  public var resolved: [Resolved]?
  /// Why an approval is not allowed even with zero findings. Empty = may approve.
  public var approveBlockers: [String]
  public var stats: Stats
  public var reviewedAt: Double
  public var extra: JSObject

  public init(pr: PrInfo, summaryKo: String, summaryEn: String, findings: [ReviewFinding], dropped: [Dropped], resolved: [Resolved]? = nil, approveBlockers: [String], stats: Stats, reviewedAt: Double, extra: JSObject = JSObject()) {
    self.pr = pr
    self.summaryKo = summaryKo
    self.summaryEn = summaryEn
    self.findings = findings
    self.dropped = dropped
    self.resolved = resolved
    self.approveBlockers = approveBlockers
    self.stats = stats
    self.reviewedAt = reviewedAt
    self.extra = extra
  }

  public init(json: JSONValue) {
    let r = RecordReader(json)
    let s = RecordReader(r.o["stats"] ?? .null)
    self.init(
      pr: PrInfo(json: r.o["pr"] ?? .null), summaryKo: r.string("summaryKo"), summaryEn: r.string("summaryEn"),
      findings: (r.o["findings"]?.arrayValue ?? []).map(ReviewFinding.init(json:)),
      dropped: (r.o["dropped"]?.arrayValue ?? []).map {
        let d = RecordReader($0)
        return Dropped(
          titleKo: d.string("titleKo"), reasonKo: d.string("reasonKo"), alreadyRaised: d.optBool("alreadyRaised"),
          extra: d.extra(["titleKo", "reasonKo", "alreadyRaised"]))
      },
      resolved: r.o["resolved"]?.arrayValue?.map {
        let d = RecordReader($0)
        return Resolved(titleKo: d.string("titleKo"), howKo: d.string("howKo"), extra: d.extra(["titleKo", "howKo"]))
      },
      approveBlockers: r.strings("approveBlockers"),
      stats: Stats(
        agyOk: s.bool("agyOk"), agySkipped: s.optBool("agySkipped"), agyCandidates: s.int("agyCandidates"), codeReviewOk: s.bool("codeReviewOk"),
        truncated: s.bool("truncated"), minutes: s.number("minutes"),
        extra: s.extra(["agyOk", "agySkipped", "agyCandidates", "codeReviewOk", "truncated", "minutes"])),
      reviewedAt: r.number("reviewedAt"),
      extra: r.extra(["pr", "summaryKo", "summaryEn", "findings", "dropped", "resolved", "approveBlockers", "stats", "reviewedAt"]))
  }

  public var json: JSONValue {
    var w = RecordWriter()
    w.put("pr", pr.json)
    w.put("summaryKo", summaryKo)
    w.put("summaryEn", summaryEn)
    w.put("findings", .array(findings.map(\.json)))
    w.put("dropped", .array(dropped.map { d in
      var x = RecordWriter()
      x.put("titleKo", d.titleKo)
      x.put("reasonKo", d.reasonKo)
      x.put("alreadyRaised", d.alreadyRaised)
      x.merge(d.extra)
      return x.json
    }))
    if let resolved {
      w.put("resolved", .array(resolved.map { r in
        var x = RecordWriter()
        x.put("titleKo", r.titleKo)
        x.put("howKo", r.howKo)
        x.merge(r.extra)
        return x.json
      }))
    }
    w.put("approveBlockers", approveBlockers)
    var st = RecordWriter()
    st.put("agyOk", stats.agyOk)
    st.put("agySkipped", stats.agySkipped)
    st.put("agyCandidates", stats.agyCandidates)
    st.put("codeReviewOk", stats.codeReviewOk)
    st.put("truncated", stats.truncated)
    st.put("minutes", stats.minutes)
    st.merge(stats.extra)
    w.put("stats", st.json)
    w.put("reviewedAt", reviewedAt)
    w.merge(extra)
    return w.json
  }
}

/// review.ts ReviewJob (one entry of reviews.json `jobs`).
public struct ReviewJob: Sendable, Equatable {
  public var id: String
  public var repo: String
  public var number: Int
  public var requester: String
  public var channel: String
  public var threadTs: String
  public var createdAt: Double
  public var status: ReviewStatus
  public var attempts: Int
  public var result: ReviewResult?
  public var docAdded: Bool?
  public var approvalMsgTs: String?
  public var approvalAt: Double?
  public var githubUrl: String?
  public var note: String?
  public var finishedAt: Double?
  /// When the worker last picked it up.
  public var startedAt: Double?
  /// What the requester wrote (guidance, never rules).
  public var request: String?
  /// The requester asked to run it again: never reuse a cached result.
  public var force: Bool?
  public var extra: JSObject

  static let fields: Set<String> = [
    "id", "repo", "number", "requester", "channel", "threadTs", "createdAt", "status", "attempts", "result", "docAdded",
    "approvalMsgTs", "approvalAt", "githubUrl", "note", "finishedAt", "startedAt", "request", "force",
  ]

  public init(
    id: String, repo: String, number: Int, requester: String, channel: String, threadTs: String, createdAt: Double, status: ReviewStatus,
    attempts: Int = 0, result: ReviewResult? = nil, docAdded: Bool? = nil, approvalMsgTs: String? = nil, approvalAt: Double? = nil,
    githubUrl: String? = nil, note: String? = nil, finishedAt: Double? = nil, startedAt: Double? = nil, request: String? = nil,
    force: Bool? = nil, extra: JSObject = JSObject()
  ) {
    self.id = id
    self.repo = repo
    self.number = number
    self.requester = requester
    self.channel = channel
    self.threadTs = threadTs
    self.createdAt = createdAt
    self.status = status
    self.attempts = attempts
    self.result = result
    self.docAdded = docAdded
    self.approvalMsgTs = approvalMsgTs
    self.approvalAt = approvalAt
    self.githubUrl = githubUrl
    self.note = note
    self.finishedAt = finishedAt
    self.startedAt = startedAt
    self.request = request
    self.force = force
    self.extra = extra
  }

  public init(json: JSONValue) {
    let r = RecordReader(json)
    self.init(
      id: r.string("id"), repo: r.string("repo"), number: r.int("number"), requester: r.string("requester"), channel: r.string("channel"),
      threadTs: r.string("threadTs"), createdAt: r.number("createdAt"), status: ReviewStatus(rawValue: r.string("status")) ?? .queued,
      attempts: r.int("attempts"), result: r.o["result"].map(ReviewResult.init(json:)), docAdded: r.optBool("docAdded"),
      approvalMsgTs: r.optString("approvalMsgTs"), approvalAt: r.optNumber("approvalAt"), githubUrl: r.optString("githubUrl"),
      note: r.optString("note"), finishedAt: r.optNumber("finishedAt"), startedAt: r.optNumber("startedAt"), request: r.optString("request"),
      force: r.optBool("force"), extra: r.extra(ReviewJob.fields))
  }

  /// In the order enqueueReview builds a job (the request fields, then id, createdAt, status, attempts), then the rest.
  public var json: JSONValue {
    var w = RecordWriter()
    w.put("repo", repo)
    w.put("number", number)
    w.put("requester", requester)
    w.put("channel", channel)
    w.put("threadTs", threadTs)
    w.put("request", request)
    w.put("force", force)
    w.put("id", id)
    w.put("createdAt", createdAt)
    w.put("status", status.rawValue)
    w.put("attempts", attempts)
    w.put("result", result?.json)
    w.put("docAdded", docAdded)
    w.put("approvalMsgTs", approvalMsgTs)
    w.put("approvalAt", approvalAt)
    w.put("githubUrl", githubUrl)
    w.put("note", note)
    w.put("finishedAt", finishedAt)
    w.put("startedAt", startedAt)
    w.merge(extra)
    return w.json
  }
}
