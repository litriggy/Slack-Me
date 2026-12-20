// The KnowledgeService the poll loop (agent C) calls: owner memory, the channel digest, history export, chat decisions and
// session memory, all on @BotActor like the TS module-level stores. Wave 2 builds one at start (see the report).
import Foundation
import SlackMeKit

@BotActor
public final class BotKnowledge: KnowledgeService {
  public let ctx: KnowledgeContext
  public let owner: OwnerMemory
  public let decisions: DecisionLog
  public let history: HistoryExport
  public let chat: ChatDecisions
  public let sessions: SessionMemory
  /// The knowledge folder pass (H) and the imported-document digest (D), private/knowledge-hub.
  public let hub: KnowledgeHub
  public let docs: DocDigest
  /// 진행 현황: knowledge/work-status.md and state/work-status.json.
  public let work: WorkStatus
  let posted: PostedLog

  /// `text`: the text-role engine (distill, digest, extract, session memory). `posted`: the loop guard's log (default:
  /// one over the state dir). `runner`: git/gh for the history export and 진행 현황 (default: ProcessRunner with the
  /// connector env).
  /// `projectsDir`: Claude Code transcripts (default <ctx.home>/.claude/projects).
  public init(
    ctx: KnowledgeContext, text: any TextEngine, posted: PostedLog? = nil, runner: (any HistoryRunner)? = nil, projectsDir: String? = nil
  ) {
    let posted = posted ?? PostedLog(stateDir: ctx.paths.stateDir, clock: ctx.clock)
    self.ctx = ctx
    self.posted = posted
    owner = OwnerMemory(ctx: ctx, text: text, posted: posted)
    decisions = DecisionLog(ctx: ctx, text: text, posted: posted)
    let runner = runner ?? ProcessHistoryRunner(env: ctx.env, stripEnv: ctx.pack.stripEnv)
    history = HistoryExport(ctx: ctx, runner: runner)
    work = WorkStatus(ctx: ctx, runner: runner)
    chat = ChatDecisions(ctx: ctx, text: text)
    sessions = SessionMemory(ctx: ctx, text: text, projectsDir: projectsDir)
    hub = KnowledgeHub(ctx: ctx, projectsDir: projectsDir)
    docs = DocDigest(ctx: ctx, text: text)
  }

  public func voiceSamples(_ n: Int) -> [String] { owner.voiceSamples(n) }

  public func ownerVoiceEligible(_ m: SlackMessage, owner o: String) -> Bool { OwnerMemoryText.voiceEligible(m, owner: o, posted: posted) }

  public func captureOwnerMessages(_ msgs: [OwnerMessage]) { owner.capture(msgs) }

  public func maybeDistill() async throws { try await owner.maybeDistill() }

  public func digest(channelName: String, items: [DigestItem]) async throws -> Int { try await decisions.digest(channelName: channelName, items: items) }

  public func maybeExtractChatDecisions(secrets: [String]) async { await chat.maybeExtract(secrets: secrets) }

  /// history.ts exportHistory never throws (each part logs its failure); the protocol allows it.
  public func exportHistory() async throws { await history.exportAll(owner: owner) }

  public func maybeRecordSessions(secrets: [String]) async { await sessions.maybeRun(secrets: secrets) }

  public func maybeBuildWorkStatus(secrets: [String]) async { await work.maybeRun(secrets: secrets) }
}
