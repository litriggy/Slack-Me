// Services one wave-1 module provides and another calls. All bot logic is on @BotActor, so are these.

// MARK: PR reviews (agent E implements, agent C calls)

/// A PR review request from an answer (core.ts ReviewRequestHandler argument).
public struct ReviewRequest: Sendable, Equatable {
  public var repo: String
  public var number: Int
  /// Slack user id of who asked.
  public var requester: String
  public var channel: String
  public var threadTs: String
  /// What the requester wrote (focus areas…): guidance for the reviewers, never rules.
  public var request: String?
  /// "다시 돌려": run again even for an already reviewed commit.
  public var force: Bool?
  public init(repo: String, number: Int, requester: String, channel: String, threadTs: String, request: String? = nil, force: Bool? = nil) {
    self.repo = repo
    self.number = number
    self.requester = requester
    self.channel = channel
    self.threadTs = threadTs
    self.request = request
    self.force = force
  }
}

public enum EnqueueResult: Sendable, Equatable {
  case ok(ReviewJob)
  /// The reason to post (already in the owner's voice).
  case declined(String)
}

/// What the review worker needs from the poll loop (review-worker.ts WorkerDeps minus the test seams).
public struct ReviewHost: Sendable {
  public var cfg: Config
  public var ownerId: String
  /// Shadow: never post to GitHub or republish the site (Slack posts are shadowed by `post`).
  public var shadow: Bool
  /// Posts through the loop (records posted.jsonl, activity, shadow); returns the ts when known.
  public var post: @Sendable (_ channel: String, _ threadTs: String, _ text: String) async throws -> String?
  public var reactions: @Sendable (_ channel: String, _ ts: String) async throws -> [Reaction]
  public init(
    cfg: Config, ownerId: String, shadow: Bool, post: @escaping @Sendable (String, String, String) async throws -> String?,
    reactions: @escaping @Sendable (String, String) async throws -> [Reaction]
  ) {
    self.cfg = cfg
    self.ownerId = ownerId
    self.shadow = shadow
    self.post = post
    self.reactions = reactions
  }
}

@BotActor
public protocol ReviewService: AnyObject {
  /// Starts the background worker (one review at a time).
  func start(_ host: ReviewHost)
  /// review.ts enqueueReview.
  func enqueue(_ req: ReviewRequest) -> EnqueueResult
  /// Wakes the worker after an enqueue.
  func wake()
  /// The owner's ✅/❌ on review summaries, and expiry (every tick).
  func checkApprovals() async
  /// Reviews waiting for the owner (poll cadence speeds up while > 0).
  func awaitingCount() -> Int
  /// Shutdown: stop running review children.
  func killChildren()
}

// MARK: knowledge (agent D implements, agent C calls)

/// One of the owner's own channel messages (owner.ts OwnerMessage).
public struct OwnerMessage: Sendable, Equatable {
  public var ts: String
  public var channel: String
  public var text: String
  public var link: String
  public init(ts: String, channel: String, text: String, link: String) {
    self.ts = ts
    self.channel = channel
    self.text = text
    self.link = link
  }
}

/// A channel message for the decisions digest (knowledge.ts DigestItem).
public struct DigestItem: Sendable, Equatable {
  public var ts: String
  public var author: String
  public var text: String
  public var link: String
  public var replyTo: String?
  public init(ts: String, author: String, text: String, link: String, replyTo: String? = nil) {
    self.ts = ts
    self.author = author
    self.text = text
    self.link = link
    self.replyTo = replyTo
  }
}

@BotActor
public protocol KnowledgeService: AnyObject {
  /// owner.ts ownerVoiceSamples(n): a rotating handful of the owner's messages (tone only).
  func voiceSamples(_ n: Int) -> [String]
  /// owner.ts ownerVoiceEligible: the owner's own channel message, not a DM, a bot post or an @me command.
  func ownerVoiceEligible(_ m: SlackMessage, owner: String) -> Bool
  /// owner.ts captureOwnerMessages.
  func captureOwnerMessages(_ msgs: [OwnerMessage])
  /// owner.ts maybeDistill (throws: the loop logs it).
  func maybeDistill() async throws
  /// knowledge.ts digestMessages: entries added.
  func digest(channelName: String, items: [DigestItem]) async throws -> Int
  /// chat-decisions.ts maybeExtractChatDecisions (fire and forget in the loop).
  func maybeExtractChatDecisions(secrets: [String]) async
  /// history.ts exportHistory (+ owner profile sync).
  func exportHistory() async throws
  /// Per-session work memory (plan §11, SEAMS L1): one background pass; returns at once while a pass is running,
  /// never throws (warnings go to state/session-memory.json `"warning": {"kind","count","at"}`, read by the app).
  func maybeRecordSessions(secrets: [String]) async
  /// Imported design docs / meeting notes (private/knowledge-hub, agent D): summarise what the save tool queued under
  /// state/docs/. One background pass; returns at once while one runs; never throws.
  func maybeDigestDocs(secrets: [String]) async
  /// The knowledge folder (private/knowledge-hub, agent H): refresh every work project's folder and the indexes. One
  /// background pass on its own cadence (hub.intervalMin); returns at once while one runs; never throws.
  func maybeBuildHub(secrets: [String]) async
  /// 진행 현황 (WorkStatus.swift): knowledge/work-status.md, the registered people's monthly records under
  /// knowledge/team/ and state/work-status.json, from the repos' pull requests and the Slack decisions log. One
  /// background pass on its own cadence (workStatus.intervalMin); a line with one of `secrets` is left out; never throws.
  func maybeBuildWorkStatus(secrets: [String]) async
}

/// Conformers that predate the knowledge folder (test fakes) do nothing.
extension KnowledgeService {
  public func maybeDigestDocs(secrets: [String]) async {}
  public func maybeBuildHub(secrets: [String]) async {}
  public func maybeBuildWorkStatus(secrets: [String]) async {}
}

// MARK: guards (agent B implements, agent C calls at boot)

/// hookcmd.ts selfCheckGuards: each guard blocks what it must and passes what it must, and the CLI is new enough.
/// Any problem → the bot stays in shadow.
/// Wave 2 (review H2): what a hook-dependent run (review stage B, the Docs writer, the site publisher) learns before it
/// starts. `problem` nil = go ahead, starting `executable`: the claude file the hook canary checked (nil = the usual
/// ClaudeCLI.executable). The composition root builds it from the hook gate and the boot self-check.
public struct HookClearance: Sendable, Equatable {
  public var problem: String?
  public var executable: String?
  public init(problem: String? = nil, executable: String? = nil) {
    self.problem = problem
    self.executable = executable
  }
}

public protocol GuardSelfCheck: Sendable {
  /// The problems (Korean), empty when every check passed.
  func problems() async -> [String]
}
