import os
import SlackMeKit

/// Fake model roles and backend: records every request and replies from handlers (default: an empty answer).
public final class FakeLLM: AnswerEngine, QuickEngine, TextEngine, ReviewEngine, LLMBackend, Sendable {
  public enum Call: Sendable, Equatable {
    case answer(AnswerRequest)
    case quick(QuickRequest)
    case text(TextRequest)
    case review(ReviewStageRequest)
    case invocation(prompt: String, system: String, model: String)
  }

  public typealias Handler<R> = @Sendable (R) throws -> ModelOutput

  private struct State {
    var calls: [Call] = []
    var answer: Handler<AnswerRequest> = { _ in ModelOutput(text: "") }
    var quick: Handler<QuickRequest> = { _ in ModelOutput(text: "") }
    var text: Handler<TextRequest> = { _ in ModelOutput(text: "") }
    var review: Handler<ReviewStageRequest> = { _ in ModelOutput(text: "") }
    var run: Handler<Invocation> = { _ in ModelOutput(text: "") }
  }
  private let state = OSAllocatedUnfairLock(initialState: State())
  public let id: BackendID
  private let caps: Capabilities

  public init(id: BackendID = .claude, capabilities: Capabilities = [.toolless, .promptOffArgv, .readOnlyConfined, .networkOff, .perRunMCP, .guardHooks, .noSavedSession, .structuredOutput, .systemPrompt]) {
    self.id = id
    caps = capabilities
  }

  public var calls: [Call] { state.withLock { $0.calls } }
  public func onAnswer(_ h: @escaping Handler<AnswerRequest>) { state.withLock { $0.answer = h } }
  public func onQuick(_ h: @escaping Handler<QuickRequest>) { state.withLock { $0.quick = h } }
  public func onText(_ h: @escaping Handler<TextRequest>) { state.withLock { $0.text = h } }
  public func onReview(_ h: @escaping Handler<ReviewStageRequest>) { state.withLock { $0.review = h } }
  public func onRun(_ h: @escaping Handler<Invocation>) { state.withLock { $0.run = h } }

  public func answer(_ r: AnswerRequest) async throws -> ModelOutput {
    let h = state.withLock { s in s.calls.append(.answer(r)); return s.answer }
    return try h(r)
  }
  public func run(_ r: QuickRequest) async throws -> ModelOutput {
    let h = state.withLock { s in s.calls.append(.quick(r)); return s.quick }
    return try h(r)
  }
  public func run(_ r: TextRequest) async throws -> ModelOutput {
    let h = state.withLock { s in s.calls.append(.text(r)); return s.text }
    return try h(r)
  }
  public func run(_ r: ReviewStageRequest) async throws -> ModelOutput {
    let h = state.withLock { s in s.calls.append(.review(r)); return s.review }
    return try h(r)
  }
  public func capabilities(_ auth: AuthMode) -> Capabilities { caps }
  public func run(_ inv: Invocation) async throws -> ModelOutput {
    let h = state.withLock { s in s.calls.append(.invocation(prompt: inv.prompt, system: inv.system, model: inv.model)); return s.run }
    return try h(inv)
  }
}

/// An in-memory Slack: messages to read, reactions, and every post it received.
public final class FakeSlack: SlackReader, SlackPoster, Sendable {
  private struct State {
    var messages: [SlackMessage] = []
    var reactions: [String: [Reaction]] = [:]
    var posts: [(post: SealedPost, verifyOnly: Bool)] = []
    var reacted: [SealedReaction] = []
    /// useOutbox: where `react` plays the send guard (consumes the sealed entry), as the real hook does.
    var outbox: Outbox?
    var nextTs = 1_700_000_000_000_001
    var failNext: [String: any Error] = [:]
    var holds: [String: Hold] = [:]
  }
  /// holdNext/release: a call that stays in flight until the test lets it go (a search that takes minutes).
  private struct Hold {
    var armed = false
    var parked: CheckedContinuation<Void, Never>?
    var watchers: [CheckedContinuation<Void, Never>] = []
  }
  private let state = OSAllocatedUnfairLock(initialState: State())
  /// The owner's user id: posts appear as his messages.
  public let ownerId: String
  public var format: TextFormat { .markdown }

  public init(ownerId: String = "U0FAKEOWNER") { self.ownerId = ownerId }

  public func add(_ m: SlackMessage) { state.withLock { $0.messages.append(m) } }
  /// Where later posts' timestamps start, in millionths (1_700_000_500_000_000 is "1700000500.000000").
  public func postTsFrom(_ n: Int) { state.withLock { $0.nextTs = n } }
  public func setReactions(channel: String, ts: String, _ r: [Reaction]) { state.withLock { $0.reactions["\(channel):\(ts)"] = r } }
  /// The next call of `method` ("search", "readThread", "post"…) throws `error`.
  public func failNext(_ method: String, _ error: any Error) { state.withLock { $0.failNext[method] = error } }
  public var posts: [SealedPost] { state.withLock { $0.posts.map(\.post) } }
  /// Every reaction it was asked to add.
  public var reacted: [SealedReaction] { state.withLock { $0.reacted } }
  /// `react` consumes the sealed entry in this outbox, as the send guard would (without it the entry stays unused).
  public func useOutbox(_ o: Outbox) { state.withLock { $0.outbox = o } }
  public var messages: [SlackMessage] { state.withLock { $0.messages } }

  /// The next call of `method` ("search", "post"…) waits until release(method), and touches Slack only then.
  public func holdNext(_ method: String) { state.withLock { $0.holds[method, default: Hold()].armed = true } }
  /// Returns once a call of `method` is waiting on holdNext.
  public func whenHeld(_ method: String) async {
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
      let now = state.withLock { s -> Bool in
        if s.holds[method]?.parked != nil { return true }
        s.holds[method, default: Hold()].watchers.append(c)
        return false
      }
      if now { c.resume() }
    }
  }
  /// Lets the waiting call of `method` go on (a later holdNext still applies to the call after it).
  public func release(_ method: String) {
    let c = state.withLock { s -> CheckedContinuation<Void, Never>? in
      let c = s.holds[method]?.parked
      s.holds[method]?.parked = nil
      return c
    }
    c?.resume()
  }

  private func pause(_ method: String) async {
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
      let watchers = state.withLock { s -> [CheckedContinuation<Void, Never>]? in
        guard var h = s.holds[method], h.armed else { return nil }
        h.armed = false
        h.parked = c
        let w = h.watchers
        h.watchers = []
        s.holds[method] = h
        return w
      }
      guard let watchers else { return c.resume() }
      watchers.forEach { $0.resume() }
    }
  }

  private func check(_ method: String) throws {
    if let e = state.withLock({ $0.failNext.removeValue(forKey: method) }) { throw e }
  }

  public func search(channels: [String], after: String, dms: Bool) async throws -> [SlackMessage] {
    await pause("search")
    try check("search")
    return state.withLock { s in s.messages.filter { channels.contains($0.channel) || (dms && $0.channel.hasPrefix("D")) } }
  }
  public func readMessage(channel: String, ts: String) async throws -> SlackMessage? {
    await pause("readMessage")
    try check("readMessage")
    return state.withLock { s in s.messages.first { $0.channel == channel && $0.ts == ts } }
  }
  public func readThread(channel: String, threadTs: String) async throws -> [SlackMessage] {
    await pause("readThread")
    try check("readThread")
    return state.withLock { s in
      s.messages.filter { $0.channel == channel && ($0.ts == threadTs || $0.threadTs == threadTs) }.jsSorted { jsNumber($0.ts) - jsNumber($1.ts) }
    }
  }
  public func readRecent(dm: String, limit: Int) async throws -> [SlackMessage] {
    await pause("readRecent")
    try check("readRecent")
    return state.withLock { s in Array(s.messages.filter { $0.channel == dm }.suffix(limit)) }
  }
  public func reactions(channel: String, ts: String) async throws -> [Reaction] {
    await pause("reactions")
    try check("reactions")
    return state.withLock { $0.reactions["\(channel):\(ts)"] ?? [] }
  }
  /// Records the post; a real post also shows up as the owner's message (verifyOnly does not).
  public func post(_ p: SealedPost, verifyOnly: Bool) async throws -> String? {
    await pause("post")
    try check("post")
    return state.withLock { s in
      s.posts.append((p, verifyOnly))
      if verifyOnly { return nil }
      let n = s.nextTs
      s.nextTs += 1
      let ts = "\(n / 1_000_000).\(jsPadStart(String(n % 1_000_000), 6, "0"))"
      s.messages.append(SlackMessage(channel: p.channel, ts: ts, threadTs: p.threadTs.isEmpty ? nil : p.threadTs, user: ownerId, userName: "owner", text: p.text))
      return ts
    }
  }
  /// Records the reaction; with useOutbox, consumes its sealed entry first (a refusal throws, as a blocked run fails).
  public func react(_ r: SealedReaction) async throws {
    await pause("react")
    try check("react")
    let outbox = state.withLock { $0.outbox }
    if let outbox, let why = try outbox.consumeReaction(channel: r.channel, ts: r.ts, emoji: r.emoji) { throw BotError(why) }
    state.withLock { $0.reacted.append(r) }
  }
}

/// The pack test/packs.test.ts uses ("fake-pack", action type fake_ping {n}), as a Pack.
public final class FakePack: Pack, Sendable {
  private struct State {
    var calls: [String] = []
    var ready = true
    var unavailable: String?
    var interrupt: String?
    var interruptText: String?
    var interruptUrl: String?
    var alwaysAsk = false
    var autoExecute = false
    var executing = 0
    var mostExecuting = 0
    var holdArmed = false
    var parked: CheckedContinuation<Void, Never>?
    var heldWatchers: [CheckedContinuation<Void, Never>] = []
  }
  private let state = OSAllocatedUnfairLock(initialState: State())
  public let info: PackDescription
  /// The config principal's name (execute records it, as the TS fake does).
  public let principalName: String

  /// Installed but unusable (Pack.unavailable): at boot (the shadow path), or later (setUnavailable, as a host that
  /// re-describes differently after a restart).
  public var unavailable: String? { state.withLock { $0.unavailable } }

  public init(principalName: String = "Alex", info: PackDescription? = nil, unavailable: String? = nil) {
    self.principalName = principalName
    self.info = info ?? PackDescription(texts: [("fakeText", "from the fake pack")], actionTypes: ["fake_ping"])
    state.withLock { $0.unavailable = unavailable }
  }

  public func setUnavailable(_ why: String?) { state.withLock { $0.unavailable = why } }
  /// Every execute from now on is cut off mid-run (PackExecuteInterrupted with this reason, and the pack's own text and
  /// link when given; nil: runs again).
  public func setInterrupted(_ reason: String?, text: String? = nil, url: String? = nil) {
    state.withLock {
      $0.interrupt = reason
      $0.interruptText = text
      $0.interruptUrl = url
    }
  }

  public var actionTypes: [String] { info.actionTypes }
  public var calls: [String] { state.withLock { $0.calls } }
  public func setReady(_ r: Bool) { state.withLock { $0.ready = r } }
  /// Every action waits for the approver's ✅ (Pack.alwaysAsk), the approver's own request included.
  public func setAlwaysAsk(_ on: Bool) { state.withLock { $0.alwaysAsk = on } }
  /// Every action runs without waiting (Pack.autoExecute).
  public func setAutoExecute(_ on: Bool) { state.withLock { $0.autoExecute = on } }
  /// The next execute waits, running, until releaseExecute().
  public func holdNextExecute() { state.withLock { $0.holdArmed = true } }
  /// Returns once an execute waits on holdNextExecute.
  public func whenExecuteHeld() async {
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
      let now = state.withLock { s -> Bool in
        if s.parked != nil { return true }
        s.heldWatchers.append(c)
        return false
      }
      if now { c.resume() }
    }
  }
  /// Lets the waiting execute go on.
  public func releaseExecute() {
    let c = state.withLock { s -> CheckedContinuation<Void, Never>? in
      defer { s.parked = nil }
      return s.parked
    }
    c?.resume()
  }
  /// The most executes that ran at once so far.
  public var mostExecuting: Int { state.withLock { $0.mostExecuting } }

  private func n(_ a: ActionRecord) -> Double { a["n"]?.numberValue ?? .nan }
  private func ns(_ a: ActionRecord) -> String { jsToString(a["n"]) }

  public func health() async throws -> PackHealth { PackHealth() }
  public func parseAction(_ obj: JSObject) async throws -> ParseActionResult {
    if case let .number(x)? = obj["n"], x > 0 { return .ok(ActionRecord(type: "fake_ping", fields: ["n": .number(x)])) }
    return .failed("n: must be a positive number")
  }
  public func describeAction(_ a: ActionRecord) async throws -> String? { "ping \(ns(a))" }
  public func actionAmount(_ a: ActionRecord) async throws -> String? { "\(ns(a)) FAKE" }
  public func actionKey(_ a: JSONValue) async throws -> String? { "ping:\(jsToString(a["n"]))" }
  public func policy(_ a: ActionRecord) async throws -> [String] { n(a) > 100 ? ["too many pings"] : [] }
  public func notReady(_ a: ActionRecord) async throws -> String? { state.withLock { $0.ready } ? nil : "fake pack is not set up here" }
  public func preflight(_ a: ActionRecord) async throws -> String { "preflight ok for \(ns(a))" }
  public func autoExecute(_ a: ActionRecord) async throws -> Bool { state.withLock { $0.autoExecute } }
  public func alwaysAsk(_ a: ActionRecord) async throws -> Bool { state.withLock { $0.alwaysAsk } }
  public func approvalRequest(_ r: ApprovalRequestInput) async throws -> String {
    "please approve #\(r.id) (\(r.preflight)) from <@\(r.requester)>\(r.dryRun ? " [dry]" : "")"
  }
  public func alreadyDone(id: String, result: String?) async throws -> String { "already #\(id) \(result ?? "running")" }
  public func execute(_ a: ActionRecord, id: String, dryRun: Bool) async throws -> ActionRun {
    let hold = state.withLock { s -> Bool in
      s.executing += 1
      s.mostExecuting = max(s.mostExecuting, s.executing)
      defer { s.holdArmed = false }
      return s.holdArmed
    }
    defer { state.withLock { $0.executing -= 1 } }
    if hold {
      await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
        let watchers = state.withLock { s -> [CheckedContinuation<Void, Never>] in
          s.parked = c
          defer { s.heldWatchers = [] }
          return s.heldWatchers
        }
        for w in watchers { w.resume() }
      }
    }
    let cut = state.withLock { s -> PackExecuteInterrupted? in
      s.calls.append("execute \(ns(a)) \(id) \(principalName)")
      return s.interrupt.map { PackExecuteInterrupted(reason: $0, text: s.interruptText, url: s.interruptUrl) }
    }
    if let cut { throw cut }
    return ActionRun(
      status: .done, result: "r\(ns(a))", text: "pinged \(ns(a)) (#\(id))",
      activity: .init(status: "success", url: "https://example.invalid/r"))
  }
}
