// Agent C's test helpers: a fake repo sync, per-instance log capture, a Core over fakes in a scratch data root.
import Foundation
import SlackMeCore
import SlackMeTesting

let OWNER_ID = "U0FAKEOWNER"

/// syncRepos without git: fixed heads, calls counted.
final class FakeRepos: RepoSyncing, @unchecked Sendable {
  private let lock = NSLock()
  private var n = 0
  let heads: [RepoHead]
  var failWith: (any Error)?
  init(heads: [RepoHead] = [RepoHead(name: "example-repo", slug: "example-org/example-repo", branch: "main", sha: "1a2b3c4", date: "2026-01-14")]) {
    self.heads = heads
  }
  var calls: Int { lock.withLock { n } }
  func sync(_ specs: [Config.Repo], maxAgeSec: Int, force: Bool) async throws -> [RepoHead] {
    let e: (any Error)? = lock.withLock {
      n += 1
      return failWith
    }
    if let e { throw e }
    return heads
  }
}

/// Log lines of one instance ("[scope] part part…"), since Log.redirect is process-wide.
final class LogLines: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: [String] = []
  var lines: [String] {
    lock.lock()
    defer { lock.unlock() }
    return stored
  }
  var log: CoreLog {
    CoreLog { [self] scope, parts in
      lock.lock()
      stored.append((["[\(scope)]"] + parts).joined(separator: " "))
      lock.unlock()
    }
  }
  func contains(_ s: String) -> Bool { lines.contains { $0.contains(s) } }
}

/// Fixed ids for approvals (else random).
final class IdSequence: @unchecked Sendable {
  private let lock = NSLock()
  private var i = 0
  private let prefix: String
  init(prefix: String = "a") { self.prefix = prefix }
  func next() -> String {
    lock.lock()
    defer { lock.unlock() }
    i += 1
    return prefix + jsPadStart(String(i), 7, "0")
  }
}

/// The fixture persona's rendered prompts (pack-less, as `npm test` sees them).
func fixturePrompts(_ root: TempDataRoot, pack: PackDescription = .none) throws -> CorePrompts {
  try CorePrompts(persona: PersonaContext(cfg: try root.config(), env: root.env(), pack: pack))
}

/// A Core over fakes, as packs.test.ts builds it (`new Core(cfg, OWNER, "Alex", "markdown")`).
@BotActor
func makeCore(
  _ root: TempDataRoot, llm: FakeLLM = FakeLLM(), pack: any Pack = NoPack(), knowledge: (any KnowledgeService)? = nil, repos: FakeRepos = FakeRepos(),
  env: [String: String] = [:], approverName: String = "Alex", format: TextFormat = .markdown, dryRun: Bool = false, clock: any Clock = SystemClock(),
  log: CoreLog = .standard, ids: IdSequence? = nil
) throws -> Core {
  var idGen: (@Sendable () -> String)?
  if let ids { idGen = { ids.next() } }
  return Core(
    cfg: try root.config(), paths: root.paths, env: root.env(env), approverUserId: OWNER_ID, approverName: approverName, format: format, dryRun: dryRun,
    prompts: try fixturePrompts(root, pack: pack.info), quick: llm, answer: llm, pack: pack, knowledge: knowledge, repos: repos, clock: clock, log: log,
    newApprovalId: idGen)
}

extension FakeLLM {
  /// Scope verdict and route for every quick run (the router's prompt says "Route the latest message.").
  func gates(scope: String = "in_scope", route: String = #"{"route":"quick","ack":"넵 볼게요"}"#) {
    onQuick { r in
      jsIncludes(r.prompt, "Classify the latest message.") ? ModelOutput(text: scope) : ModelOutput(text: route)
    }
  }
  var answerRequests: [AnswerRequest] { calls.compactMap { if case let .answer(r) = $0 { r } else { nil } } }
  var quickRequests: [QuickRequest] { calls.compactMap { if case let .quick(r) = $0 { r } else { nil } } }
}
