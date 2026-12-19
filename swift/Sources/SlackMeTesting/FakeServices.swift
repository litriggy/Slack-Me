import os
import SlackMeKit

/// A ReviewService that records what the core asked (enqueue decides with a closure; default: accept).
@BotActor
public final class FakeReviewService: ReviewService {
  public private(set) var started: ReviewHost?
  public private(set) var requests: [ReviewRequest] = []
  public private(set) var wakes = 0
  public private(set) var approvalChecks = 0
  public var awaiting = 0
  public var decide: (ReviewRequest) -> EnqueueResult = { r in
    .ok(ReviewJob(id: "fake0001", repo: r.repo, number: r.number, requester: r.requester, channel: r.channel, threadTs: r.threadTs, createdAt: 0, status: .queued, request: r.request, force: r.force))
  }

  public init() {}
  public func start(_ host: ReviewHost) { started = host }
  public func enqueue(_ req: ReviewRequest) -> EnqueueResult {
    requests.append(req)
    return decide(req)
  }
  public func wake() { wakes += 1 }
  public func checkApprovals() async { approvalChecks += 1 }
  public func awaitingCount() -> Int { awaiting }
  public nonisolated func killChildren() {}
}

/// A KnowledgeService with canned voice samples that records every call.
@BotActor
public final class FakeKnowledgeService: KnowledgeService {
  public var samples: [String] = []
  public private(set) var captured: [OwnerMessage] = []
  public private(set) var digested: [(channelName: String, items: [DigestItem])] = []
  public private(set) var calls: [String] = []

  public init() {}
  public func voiceSamples(_ n: Int) -> [String] { Array(samples.prefix(n)) }
  public func ownerVoiceEligible(_ m: SlackMessage, owner: String) -> Bool { m.user == owner && !m.channel.hasPrefix("D") }
  public func captureOwnerMessages(_ msgs: [OwnerMessage]) { captured += msgs }
  public func maybeDistill() async throws { calls.append("distill") }
  public func digest(channelName: String, items: [DigestItem]) async throws -> Int {
    digested.append((channelName, items))
    return items.count
  }
  public func maybeExtractChatDecisions(secrets: [String]) async { calls.append("chatDecisions") }
  public func exportHistory() async throws { calls.append("history") }
  public func maybeRecordSessions(secrets: [String]) async { calls.append("sessions") }
}

/// A GuardSelfCheck with fixed problems (empty: every guard passes).
public struct FakeGuardSelfCheck: GuardSelfCheck {
  public var found: [String]
  public init(_ found: [String] = []) { self.found = found }
  public func problems() async -> [String] { found }
}

/// ReviewPages for tests of its consumers (E): records every call, returns canned HTML and writes nothing.
public final class FakeReviewPages: ReviewPages, Sendable {
  private let state = OSAllocatedUnfairLock<(sites: [[SiteEntry]], tours: [String])>(initialState: ([], []))
  public let html: String
  public init(html: String = "<html>fake site</html>") { self.html = html }
  public var renderedSites: [[SiteEntry]] { state.withLock { $0.sites } }
  public var tours: [String] { state.withLock { $0.tours } }
  public func renderSite(_ entries: [SiteEntry], updatedAtMs: Int) -> String {
    state.withLock { $0.sites.append(entries) }
    return html
  }
  public func writeTour(job: ReviewJob, result: ReviewResult, dir: String?, base: String?, clone: String?) async throws -> String {
    let file = JSPath.join(dir ?? "/tmp", "\(job.repo.split(separator: "/").last ?? "")-\(job.number)-\(jsSlice(result.pr.headSha, 0, 7)).html")
    state.withLock { $0.tours.append(file) }
    return file
  }
}
