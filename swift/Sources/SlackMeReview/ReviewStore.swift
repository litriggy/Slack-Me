import SlackMeKit

// state/reviews.json (review.ts reviewStore, getJob, updateJob): {"jobs": [...]}, the last 200 jobs. Rollback-safe:
// a change re-encodes only the job it targets, merged into that job's object in place (keys keep their positions, new
// keys go last); every other job and any other top-level key is written back exactly as it was read. So a record this
// code cannot fully decode (an unknown status, a newer field) is never rewritten by a change to another job.

public struct ReviewStore: Sendable {
  public let store: JsonStore

  public init(stateDir: String) {
    store = JsonStore("reviews.json", dir: stateDir) { ["jobs": []] }
  }

  public var file: String { store.file }

  /// The raw job objects, in file order.
  func rawJobs() -> [JSONValue] { store.read()["jobs"]?.arrayValue ?? [] }

  /// `reviewStore.read().jobs`, decoded leniently.
  public func jobs() -> [ReviewJob] { rawJobs().map(ReviewJob.init(json:)) }

  /// getJob
  public func job(_ id: String) -> ReviewJob? {
    rawJobs().first { jsStrictEquals(RecordReader($0).string("id"), id) }.map(ReviewJob.init(json:))
  }

  /// The first job whose status (as written, not as decoded) is "queued": the worker's next job.
  public func nextQueued() -> ReviewJob? {
    rawJobs().first { RecordReader($0).string("status") == "queued" }.map(ReviewJob.init(json:))
  }

  /// Wave 2: a job queued while the bot ran in shadow carries `"shadow": true` (a field TS ignores).
  public static func isShadowJob(_ raw: JSONValue) -> Bool { raw["shadow"] == .bool(true) }

  /// The first queued job of this mode: shadow runs only the jobs it queued itself, live never runs those.
  public func nextQueued(shadow: Bool) -> ReviewJob? {
    rawJobs().first { RecordReader($0).string("status") == "queued" && ReviewStore.isShadowJob($0) == shadow }.map(ReviewJob.init(json:))
  }

  /// updateJob: changes the job with this id and returns it as written; nil (nothing written) when there is none.
  @discardableResult
  public func update(_ id: String, _ fn: (inout ReviewJob) -> Void) throws -> ReviewJob? {
    var out: ReviewJob?
    try mutate { jobs in
      guard let i = jobs.firstIndex(where: { jsStrictEquals(RecordReader($0).string("id"), id) }) else { return }
      var j = ReviewJob(json: jobs[i])
      fn(&j)
      jobs[i] = ReviewStore.merge(jobs[i], j.json)
      out = j
    }
    return out
  }

  /// The whole job list, raw (enqueue's push + slice(-200), boot recovery). Other top-level keys are kept.
  public func mutate(_ fn: (inout [JSONValue]) throws -> Void) throws {
    try store.update { v in
      var o = v.objectValue ?? JSObject()
      var jobs = o["jobs"]?.arrayValue ?? []
      try fn(&jobs)
      o["jobs"] = .array(jobs)
      v = .object(o)
    }
  }

  /// `Object.assign`-like, recursively for nested objects (result, result.pr, result.stats): `new`'s keys into `old`
  /// (existing keys keep their position, new ones go last), keys `new` lacks removed; arrays and scalars replaced.
  static func merge(_ old: JSONValue, _ new: JSONValue) -> JSONValue {
    guard var o = old.objectValue, let n = new.objectValue else { return new }
    for (k, v) in n { o[k] = o[k].map { merge($0, v) } ?? v }
    for k in o.keys where !n.contains(k) { o[k] = nil }
    return .object(o)
  }
}
