// core.ts: the transport-agnostic core. It never touches Slack itself and decides everything deterministically except
// the answer text: the scope gate and the router (in parallel), the answer run from the repos, the output gate, a PR
// review hand-off, and the approval flow around pack actions — dedupe, policy, the approver's ✅ / ❌, the deadline, the
// single execution claim. The pack does the rest (through `any Pack`, which crosses a process boundary in Swift).
import Foundation
import SlackMeKit

// MARK: core.ts helpers

public enum CoreText {
  private static let mdBold = JSRegex(#"(^|[\s(>])\*([^*\n]+)\*(?=[\s).,:]|$)"#, "gm")
  private static let mdItalic = JSRegex(#"(^|\s)_([^_\n]+)_(?=\s|$)"#, "gm")
  private static let mention = JSRegex(#"<@[A-Z0-9]+(?:\|[^>]*)?>"#, "g")
  private static let mentionParts = JSRegex(#"<@([A-Z0-9]+)(?:\|([^>]*))?>"#, "g")

  /// The router's view of a line: his mention reads "@<his name>", anyone else's "@<their label>" (or "@<id>"). The
  /// router knows him only by name; a raw `<@U…|handle>` made it read a plain mention of him as someone else's.
  public static func readableMentions(_ s: String, ownerId: String, ownerName: String) -> String {
    mentionParts.replace(s) { m in
      let id = m[1] ?? ""
      if !ownerId.isEmpty && !ownerName.isEmpty && jsStrictEquals(id, ownerId) { return "@\(ownerName)" }
      let label = jsTrim(m[2] ?? "")
      return "@\(label.isEmpty ? id : label)"
    }
  }

  /// The user ids a text @-mentions, in order.
  public static func mentionedIds(_ s: String) -> [String] { mentionParts.allMatches(in: s).compactMap { $0[1] } }

  /// A teammate's message on a passive trigger (a thread reply, a channel question) that @-mentions people, none of them
  /// the owner, is for them: held back before any model run. His own messages, DMs, mentions of him and a message that
  /// names him in plain text (`ownerName`, any case) never are: the router decides those.
  public static func forOthersOnly(reason: TriggerReason, requester: String, ownerId: String, ownerName: String = "", text: String) -> Bool {
    if jsStrictEquals(requester, ownerId) { return false }
    switch reason {
    case .question, .followup, .thread:
      let ids = mentionedIds(text)
      if ids.isEmpty || ids.contains(where: { jsStrictEquals($0, ownerId) }) { return false }
      let name = jsTrim(ownerName)
      return name.isEmpty || !mentionParts.replace(text, with: "").localizedCaseInsensitiveContains(name)
    case .mention, .botMention, .dm: return false
    }
  }

  /// toMarkdown: the Slack mrkdwn bits used in fixed texts → standard markdown for the MCP sender.
  public static func toMarkdown(_ s: String) -> String {
    mdItalic.replace(mdBold.replace(s, with: "$1**$2**"), with: "$1*$2*")
  }

  /// Review M7: `text` in parts of at most `limit` UTF-16 units — at paragraph breaks, else line breaks, else between
  /// characters — a ``` block cut in two closed at the end of one part and reopened in the next. One part when it fits.
  public static func splitLong(_ text: String, limit: Int) -> [String] {
    guard text.utf16.count > limit else { return [text] }
    let fence = "```"
    var out: [String] = []
    var open = false
    for var part in pack(text, limit: limit - 2 * (fence.utf16.count + 1), seps: ["\n\n", "\n"]) {
      if open { part = fence + "\n" + part }
      open = part.components(separatedBy: fence).count % 2 == 0
      out.append(open ? part + "\n" + fence : part)
    }
    return out
  }

  /// Greedy: pieces split at `seps[0]` joined back while they fit; a piece over the limit is split at the next separator
  /// (none left: between characters, never inside one).
  private static func pack(_ text: String, limit: Int, seps: [String]) -> [String] {
    if text.utf16.count <= limit { return [text] }
    guard let sep = seps.first else {
      var out: [String] = []
      var cur = ""
      var n = 0
      for ch in text {
        if n + ch.utf16.count > limit && !cur.isEmpty {
          out.append(cur)
          cur = ""
          n = 0
        }
        cur.append(ch)
        n += ch.utf16.count
      }
      if !cur.isEmpty { out.append(cur) }
      return out
    }
    var out: [String] = []
    var cur: String?
    for piece in text.components(separatedBy: sep) {
      for p in pack(piece, limit: limit, seps: Array(seps.dropFirst())) {
        if let c = cur, c.utf16.count + sep.utf16.count + p.utf16.count <= limit {
          cur = c + sep + p
        } else {
          if let c = cur { out.append(c) }
          cur = p
        }
      }
    }
    if let cur { out.append(cur) }
    return out
  }

  /// stripMentions: "<@U123|name> 리뷰해줘" → "리뷰해줘".
  public static func stripMentions(_ s: String) -> String { jsTrim(mention.replace(s, with: "")) }

  /// Triggers where nobody explicitly called the bot: never post refusals or errors for these.
  public static let passive: Set<TriggerReason> = [.question, .dm, .followup, .thread]
  /// Whether the router's `to` says the latest message is not for the owner, so the bot stays out (the owner's rule: answer
  /// only what is asked of him). A teammate's thread reply (followup, thread) is answered only when it is for the
  /// owner; a mention only stays out when it is for someone else (a "cc"); a channel question when it is for someone
  /// else or the router gave no addressee. The owner's own messages, bot mentions and 1:1 DMs are never held back here.
  public static func notForOwner(reason: TriggerReason, requester: String, ownerId: String, to: Route.Addressee) -> Bool {
    if jsStrictEquals(requester, ownerId) { return false }
    switch reason {
    case .botMention, .dm: return false
    case .mention: return to == .other
    case .question: return to == .other || to == .unknown
    case .followup, .thread: return to != .owner
    }
  }

  /// How long after a message the same person's next one still counts as going on with it.
  public static let burstWindowSec = 90.0

  /// Emoji shortcodes (":pray:") and Slack mentions ("<@U…>"); every other character that is not a letter or a digit goes too.
  private static let emojiCode = JSRegex(#":[a-z0-9_+'-]+:|<[@#!][^>]*>"#, "g")
  /// A closing line once that is gone: thanks, an acknowledgement, a "please", laughter.
  private static let closingWords = JSRegex(
    #"^(?:감사(?:합니다|해요|드립니다|드려요|요)?|고맙(?:습니다|아요)|고마워요?|땡큐|ㄱㅅ|ㄳ|thanks?|thankyou|thx|ty|넵|네|넹|옙|예|ㅇㅋ|오케이|ok|okay|잘?부탁(?:드립니다|드려요|합니다|해요)|수고(?:하세요|하셨습니다|하셨어요|많으셨습니다)|ㅎ|ㅋ|ㅠ|ㅜ)+$"#)

  /// A line that asks and tells nothing: a thanks, an acknowledgement, a "please", laughter or only emoji. After one,
  /// the message before it is answered on its own (the scope gate reads such a line alone as chit-chat).
  public static func isFiller(_ text: String) -> Bool {
    let letters = String(jsToLowerCase(emojiCode.replace(text, with: "")).filter { $0.isLetter || $0.isNumber })
    return letters.isEmpty || closingWords.test(letters)
  }

  /// Whether `next` goes on from the same person's message at `fromTs`: theirs, within burstWindowSec, @-mentioning no
  /// one but the owner, and more than a closing line (isFiller).
  static func goesOn(fromTs: String, next: (user: String, ts: String, text: String), requester: String, ownerId: String) -> Bool {
    jsStrictEquals(next.user, requester) && jsNumber(next.ts) - jsNumber(fromTs) <= burstWindowSec
      && mentionedIds(next.text).allSatisfy { jsStrictEquals($0, ownerId) } && !isFiller(next.text)
  }
  /// Whether someone else's passive message (a thread reply or a DM) is one of several they sent in a row: the very
  /// next line of the conversation is theirs too, within burstWindowSec, and @-mentions no one but the owner. Then only
  /// that later message is answered, with this one in its context. `later`: the conversation after the message, in
  /// order, the bot's posts too (they are the owner's lines: a reply between them ends the run).
  public static func burst(reason: TriggerReason, requester: String, ownerId: String, messageTs: String, later: [(user: String, ts: String, text: String)]) -> Bool {
    guard [.thread, .followup, .dm].contains(reason), !jsStrictEquals(requester, ownerId), let next = later.first else { return false }
    return goesOn(fromTs: messageTs, next: next, requester: requester, ownerId: ownerId)
  }

  /// How many of the same person's passive messages right before this one it goes on from: the ones skipped as a burst,
  /// each going on to the next (goesOn), nobody else's line between. `text`: the message's own; `earlier`: the
  /// conversation before it, in order.
  public static func goesOnFrom(
    reason: TriggerReason, requester: String, ownerId: String, messageTs: String, text: String, earlier: [(user: String, ts: String, text: String)]
  ) -> Int {
    guard [.thread, .followup, .dm].contains(reason), !jsStrictEquals(requester, ownerId) else { return 0 }
    var count = 0
    var next = (user: requester, ts: messageTs, text: text)
    for x in earlier.reversed() {
      guard jsStrictEquals(x.user, requester), goesOn(fromTs: x.ts, next: next, requester: requester, ownerId: ownerId) else { break }
      count += 1
      next = x
    }
    return count
  }

  /// `x.toFixed(digits)` for log lines: JSCompat's jsToFixed (one implementation, vectored).
  public static func toFixed(_ x: Double, _ digits: Int) -> String { jsToFixed(x, digits) }

  /// " · 판단 4.1s · 모델 20.3s": the named spans of at least 0.1 s, in order ("" when none is).
  public static func durations(_ spans: [(String, Int)]) -> String {
    spans.filter { $0.1 >= 100 }.map { " · \($0.0) \(toFixed(Double($0.1) / 1000, 1))s" }.joined()
  }
}

// MARK: Core

/// Where a PR review request went (core.ts ReviewRequestHandler result).
public enum ReviewDecision: Sendable, Equatable {
  case ok
  /// The reason to post (in the owner's voice).
  case declined(String)
}

/// core.ts RespondInput.
public struct RespondInput: Sendable {
  public var channel: String
  public var threadTs: String
  public var messageTs: String
  /// Slack user id of the asker.
  public var requester: String
  public var reason: TriggerReason
  public var thread: [ThreadLine]
  /// Puts the 🤖 reaction on the message right away (deep answers only); the answer follows.
  public var react: (@BotActor @Sendable () async throws -> Void)?
  /// The owner already replied after this message in its thread or DM: mark it seen and stay out.
  public var ownerAnswered: Bool
  /// The same person went on right after this message (CoreText.burst): mark it seen and stay out; their last message
  /// is answered, with this one in its context.
  public var burst: Bool
  /// This bot's own posts in the conversation after this message (another answer posted them while this one waited).
  public var repliedAfter: [String]
  /// How many of the same person's messages right before this one it goes on from (CoreText.goesOnFrom): the scope
  /// gate, the router and the answer take them as one message.
  public var together: Int
  public init(
    channel: String, threadTs: String, messageTs: String, requester: String, reason: TriggerReason, thread: [ThreadLine],
    react: (@BotActor @Sendable () async throws -> Void)? = nil, ownerAnswered: Bool = false, burst: Bool = false, repliedAfter: [String] = [],
    together: Int = 0
  ) {
    self.channel = channel
    self.threadTs = threadTs
    self.messageTs = messageTs
    self.requester = requester
    self.reason = reason
    self.thread = thread
    self.react = react
    self.ownerAnswered = ownerAnswered
    self.burst = burst
    self.repliedAfter = repliedAfter
    self.together = together
  }
}

/// core.ts OutPost.
public struct OutPost: Sendable, Equatable {
  public var text: String
  /// Set on an approval prompt: after posting, bind its ts (Core.bind).
  public var approvalId: String?
  public init(text: String, approvalId: String? = nil) {
    self.text = text
    self.approvalId = approvalId
  }
}

/// core.ts RespondResult.
public struct RespondResult: Sendable, Equatable {
  public enum Status: String, Sendable { case posted, skipped, duplicate, refused, error }
  public var status: Status
  public var posts: [OutPost]
  public var note: String?
  /// How the answer was made (activity log): router decision and model.
  public var route: String?
  public var model: String?
  /// The answering run's reported cost (an estimate on the dashboard).
  public var costUsd: Double?
  public init(status: Status, posts: [OutPost] = [], note: String? = nil, route: String? = nil, model: String? = nil, costUsd: Double? = nil) {
    self.status = status
    self.posts = posts
    self.note = note
    self.route = route
    self.model = model
    self.costUsd = costUsd
  }
}

/// The rendered prompts and fixed replies the core uses (TS module constants ANSWER_SYSTEM_PROMPT, SCOPE_SYSTEM_PROMPT,
/// ROUTE_SYSTEM, REFUSAL_PERSONAL, REFUSAL_OFF_TOPIC), from the persona built at start.
public struct CorePrompts: Sendable, Equatable {
  public var answerSystem: String
  /// The scope template rendered; {APPROVER} is filled per run.
  public var scopeSystem: String
  /// The route template rendered; {OWNER} is filled per run.
  public var routeSystem: String
  public var refusalPersonal: String
  public var refusalOffTopic: String
  public init(persona: PersonaContext) throws {
    answerSystem = try persona.render(PromptTemplates.answerSystem)
    scopeSystem = try persona.render(PromptTemplates.scope)
    routeSystem = try persona.render(PromptTemplates.route)
    refusalPersonal = persona.refusalPersonal
    refusalOffTopic = persona.refusalOffTopic
  }
}

@BotActor
public final class Core {
  public let approvals: Approvals
  /// The principal's Slack id: whose mention counts, whose ✅ approves (APPROVER_USER_ID).
  public let approverUserId: String
  /// APPROVER_NAME || "the bot owner" (the prompts' {APPROVER}/{OWNER}; not the persona's fallback).
  public let approverName: String
  /// The connector and Web API transports both post standard markdown.
  public let format: TextFormat
  /// DRY_RUN=1 or shadow: pack actions are dry runs.
  public let dryRun: Bool
  /// Shadow (wave 2, lead decision): nothing leaves the machine and no approval changes. An approved, rejected,
  /// owner-requested or auto-run action never reaches the pack — not even as a dry run (TS called execute with dryRun:
  /// true and trusted the pack to act on nothing) — and its record stays as it is (pending ones stay pending, so the
  /// live bot acts on them, or expires them visibly, once live resumes). The would-be decision is recorded once per
  /// approval per process (an `action` activity line with status "shadow", and ApprovalText.shadowSkipped through
  /// post(), i.e. state/shadow.log). Expiry runs as usual.
  public let shadow: Bool
  /// Shadow: approvals whose would-be decision this process has already recorded (never repeated every tick).
  private var shadowLogged = Set<String>()
  /// The pack's actions run one at a time: answers run side by side (answer.maxConcurrent), and two actions on one
  /// account at once could collide (a chain nonce, say).
  private let actions = SerialLane()
  /// Set by the front-end that runs PR reviews; without it review requests are declined politely.
  public var onReviewRequest: ((ReviewRequest) -> ReviewDecision)?

  private let cfg: Config
  private let prompts: CorePrompts
  private let quick: any QuickEngine
  private let answerEngine: any AnswerEngine
  private let pack: any Pack
  private let knowledge: (any KnowledgeService)?
  private let repos: any RepoSyncing
  private let seen: SeenSet
  private let activity: ActivityLog
  private let clock: any Clock
  private let env: BotEnv
  private let log: CoreLog
  private let ttlMs: Double

  public init(
    cfg: Config, paths: Paths, env: BotEnv, approverUserId: String, approverName: String, format: TextFormat = .markdown, dryRun: Bool,
    prompts: CorePrompts, quick: any QuickEngine, answer: any AnswerEngine, pack: any Pack, knowledge: (any KnowledgeService)?,
    repos: any RepoSyncing, clock: any Clock = SystemClock(), log: CoreLog = .standard, newApprovalId: (@Sendable () -> String)? = nil,
    shadow: Bool = false
  ) {
    self.cfg = cfg
    self.env = env
    self.approverUserId = approverUserId
    self.approverName = approverName
    self.format = format
    self.dryRun = dryRun || shadow
    self.shadow = shadow
    self.prompts = prompts
    self.quick = quick
    answerEngine = answer
    self.pack = pack
    self.knowledge = knowledge
    self.repos = repos
    self.clock = clock
    self.log = log
    ttlMs = pack.info.approvalControls.ttlMin * 60_000
    let keyPack = pack
    let key: @Sendable (JSONValue) async throws -> String = { try await PackActions.key($0, pack: keyPack) }
    if let newApprovalId {
      approvals = Approvals(ttlMs: ttlMs, dir: paths.stateDir, clock: clock, key: key, newId: newApprovalId)
    } else {
      approvals = Approvals(ttlMs: ttlMs, dir: paths.stateDir, clock: clock, key: key)
    }
    seen = SeenSet(dir: paths.stateDir)
    activity = ActivityLog(stateDir: paths.stateDir, clock: clock)
  }

  /// `APPROVER_NAME || "the bot owner"` (core.ts constructor default).
  public nonisolated static func approverName(env: BotEnv) -> String {
    let n = env["APPROVER_NAME"] ?? ""
    return n.isEmpty ? "the bot owner" : n
  }

  private func handles(_ type: String) -> Bool { PackActions.handles(pack, type) }

  /// What a post says, made safe to send: the bot's own secret values (knownSecrets) and every secret shape are
  /// redacted from the text as given and again after each rewrite (`steps`, such as the reply's style guard and the
  /// mrkdwn conversion; then Markdown for that format), since a rewrite may change a character a match needs. What
  /// was found is logged with `at` (which message or approval), never the value. No visible marker: the loop records
  /// every post (posted.jsonl) as the loop guard.
  public func out(_ text: String, steps: [(String) -> String] = [], at: String? = nil) -> String {
    let secrets = Egress.knownSecrets(env: env, secretFileEnvs: pack.info.secretFileEnvs)
    var found: [String] = []
    func clean(_ s: String) -> String {
      let r = Egress.redacting(s, secrets: secrets)
      for f in r.found where !found.contains(f) { found.append(f) }
      return r.text
    }
    var s = clean(text)
    for step in steps { s = clean(step(s)) }
    if format == .markdown { s = clean(CoreText.toMarkdown(s)) }
    if !found.isEmpty { log.write("egress", "비밀값으로 보이는 부분을 가리고 보냄 (\(found.joined(separator: ", ")))\(at.map { " \($0)" } ?? "")") }
    return s
  }


  // MARK: respond

  public func respond(_ input: RespondInput) async throws -> RespondResult {
    if !(try seen.claim("\(input.channel):\(input.messageTs)")) { return RespondResult(status: .duplicate) }
    // He already answered it himself: his reply stands (claimed above, so the next tick does not retry it).
    if input.ownerAnswered {
      log.write("answer", "주인이 이미 답함 · 건너뜀 \(input.channel) \(input.messageTs)")
      return RespondResult(status: .skipped, note: "owner-answered")
    }
    // They went on right away: one answer, to their last message, which has this one in its context.
    if input.burst {
      log.write("answer", "같은 사람이 이어서 보냄 · 마지막 메시지에서 함께 답함 \(input.channel) \(input.messageTs)")
      return RespondResult(status: .skipped, note: "burst")
    }
    // It @-mentions only other people: theirs, decided without a model run.
    if let latest = input.thread.last(where: { $0.ts == input.messageTs }),
      CoreText.forOthersOnly(reason: input.reason, requester: input.requester, ownerId: approverUserId, ownerName: approverName, text: latest.text)
    {
      log.write("answer", "\(input.messageTs) \(input.reason.rawValue): 다른 사람만 부름 · 답하지 않음 \(input.channel)")
      return RespondResult(status: .skipped, note: "not-for-owner")
    }
    let convo = input.thread.map { t in "\(t.isBot ? "(bot) " : t.otherBot ? "(other bot) " : "")\(t.user): \(t.text)" }.joined(separator: "\n")
    // The router's view: his lines and the bot's under his name, every mention as @name (whom it is for is its question).
    let routeConvo = input.thread.map { t in
      let who = (t.isBot || t.fromOwner) && !approverName.isEmpty ? approverName : t.user
      let text = CoreText.readableMentions(t.text, ownerId: approverUserId, ownerName: approverName)
      return "\(t.isBot ? "(bot) " : t.otherBot ? "(other bot) " : "")\(who): \(text)"
    }.joined(separator: "\n")

    // 1) the scope gate (tool-less, fails closed) and, in parallel, the router: how much thinking this needs. The repos
    //    refresh starts at once too, so an answer does not wait for it after the gates (a refusal leaves it running).
    let startedAt = clock.nowMs()
    let syncer = repos
    let specs = cfg.repos
    let maxAgeSec = cfg.repoMaxAgeSec
    let headsTask = Task { @BotActor in try await syncer.sync(specs, maxAgeSec: maxAgeSec, force: false) }
    // The scope gate reads a run as one message: the same person's lines it goes on from, joined with the latest.
    var scopeConvo = convo
    let run = input.thread.suffix(input.together + 1)
    if input.together > 0, let last = run.last, run.count > 1, run.allSatisfy({ $0.user == last.user && !$0.isBot && !$0.otherBot }) {
      let head = input.thread.dropLast(run.count).map { t in "\(t.isBot ? "(bot) " : t.otherBot ? "(other bot) " : "")\(t.user): \(t.text)" }
      scopeConvo = (head + ["\(last.user): " + run.map(\.text).joined(separator: "\n")]).joined(separator: "\n")
    }
    async let verdictRun = Scope.classify(convo: scopeConvo, approverName: approverName, renderedSystem: prompts.scopeSystem, engine: quick, log: log)
    async let routeRun = Router.route(
      convo: routeConvo, ownerName: approverName, renderedSystem: prompts.routeSystem, model: cfg.answer.routerModel, engine: quick, log: log,
      together: input.together)
    let (verdict, route) = await (verdictRun, routeRun)
    let gatedAt = clock.nowMs()
    if verdict != .inScope {
      log.write("scope", "\(verdict.rawValue) \(input.channel) \(input.messageTs)")
      // The owner refuses only personal questions (someone's own life, résumé or personal projects, and credentials), and
      // only one asked straight at him gets the refusal posted. Anything else not for the bot (small talk, a prompt that
      // tries to change its rules, a gate that failed) and every passive trigger (channel questions, DMs, thread replies)
      // just stays unanswered, for the owner to answer himself.
      if verdict != .personal || CoreText.passive.contains(input.reason) { return RespondResult(status: .skipped, note: verdict.rawValue) }
      return RespondResult(status: .refused, posts: [OutPost(text: out(prompts.refusalPersonal))], note: verdict.rawValue)
    }

    // 2) not asked of the owner (the router's "to"): stay out, silently, whatever the trigger allowed.
    if CoreText.notForOwner(reason: input.reason, requester: input.requester, ownerId: approverUserId, to: route.to) {
      let why = route.to == .unknown ? "받는 사람을 판단하지 못함(라우터)" : "나에게 한 말이 아님(to=\(route.to.rawValue))"
      log.write("answer", "\(input.messageTs) \(input.reason.rawValue): \(why) · 답하지 않음 \(input.channel)")
      return RespondResult(status: .skipped, note: route.to == .unknown ? "no-addressee" : "not-for-owner")
    }

    // 3) a deep answer takes a while: the 🤖 reaction says it is coming (never a text line; a failure only logs)
    let deep = route.route == .deep
    var reactTask: Task<Void, Never>?
    if deep, let react = input.react {
      let log = self.log
      reactTask = Task { @BotActor in
        do { try await react() } catch { log.write("answer", "🤖 반응 실패:", jsSlice(jsMessage(error), 0, 160)) }
      }
    }

    // 4) answer from repos + knowledge only: quick → lighter model; deep → strongest model, high effort
    let heads = try await headsTask.value
    let syncedAt = clock.nowMs()
    let a = cfg.answer
    let model = deep ? a.model : a.quickModel
    let raw: String
    let costUsd: Double?
    do {
      let prompt = AnswerPrompt.build(
        thread: input.thread, heads: heads, trigger: input.reason.rawValue, ownerName: approverName, samples: knowledge?.voiceSamples(10) ?? [],
        repliedAfter: input.repliedAfter, together: input.together)
      let r = try await answerEngine.answer(
        AnswerRequest(prompt: prompt, system: prompts.answerSystem, model: model, effort: deep ? a.deepEffort : a.quickEffort, timeoutSec: a.timeoutSec, packTools: true))
      raw = r.text
      costUsd = r.costUsd
      // Where the time went: the gates (scope and route), the repos refresh still running after them, the model.
      let took = CoreText.durations([("판단", gatedAt - startedAt), ("레포", syncedAt - gatedAt), ("모델", clock.nowMs() - syncedAt)])
      log.write("answer", "\(input.messageTs) \(route.route.rawValue)(\(model)) cost=$\(r.costUsd.map { CoreText.toFixed($0, 3) } ?? "?")\(took)")
      await reactTask?.value  // the 🤖 lands before the answer
    } catch {
      log.write("answer", "claude 실패:", jsMessage(error))
      await reactTask?.value
      if CoreText.passive.contains(input.reason) { return RespondResult(status: .error) }
      return RespondResult(status: .error, posts: [OutPost(text: out(AnswerText.error))])
    }
    let parsed = await Answer.parse(raw, pack: pack)
    if parsed.skip { return RespondResult(status: .skipped, costUsd: costUsd) }

    // 5) the output gate
    let gate = "\(parsed.reply)\n\(JSONWriter.stringify(.array((parsed.intents ?? []).map(\.json))))\n\(JSONWriter.stringify(parsed.review?.json ?? .object([:])))"
    if Egress.containsPrivateTerm(gate, terms: Egress.privateTerms(env: env)) != nil {
      log.write("scope", "private term blocked \(input.messageTs)")
      return RespondResult(status: .refused, posts: [OutPost(text: out(prompts.refusalPersonal))], note: "private-term", costUsd: costUsd)
    }

    // A PR review runs in the background; if it can't be queued, say why instead of "starting…".
    if let review = parsed.review {
      let asked = input.thread.first { jsStrictEquals($0.ts, input.messageTs) }?.text ?? ""
      let req = ReviewRequest(
        repo: review.repo, number: review.number, requester: input.requester, channel: input.channel, threadTs: input.threadTs,
        request: jsSlice(CoreText.stripMentions(asked), 0, 1000), force: review.rerun ? true : nil)
      let r = onReviewRequest?(req) ?? .declined("PR 리뷰는 지금 이 경로로는 못 해요.")
      let outcome: String = if case let .declined(reason) = r { "거절 (\(reason))" } else { "접수" }
      log.write("review", "요청 \(req.repo)#\(req.number) → \(outcome)")
      if case let .declined(reason) = r {
        return RespondResult(status: .posted, posts: [OutPost(text: out(AnswerText.reviewDeclined(reason)))], note: "review-declined", costUsd: costUsd)
      }
    }

    var posts: [OutPost] = []
    // No automatic "기준: repo@sha" footer any more; old footers copied from earlier replies are still dropped.
    let body = Answer.replyBody(parsed.reply)
    if !body.isEmpty {
      // From the reply as the model wrote it: the style guard and the conversion may rewrite part of a secret.
      var steps: [(String) -> String] = [{ Answer.replyBody($0) }]
      if format == .mrkdwn { steps.append { Answer.toMrkdwn($0) } }
      posts.append(OutPost(text: out(parsed.reply, steps: steps, at: input.messageTs)))
    }
    if let e = parsed.intentError { log.write("answer", "action 무시:", e) }
    // Several actions run one after another, in order (each is its own approval and result line).
    for intent in parsed.intents ?? [] { posts.append(await proposal(input, intent)) }
    return RespondResult(status: .posted, posts: posts, route: route.route.rawValue, model: model, costUsd: costUsd)
  }

  // MARK: the approval flow

  /// One pack action from an answer: already done → say so; policy / readiness; the owner's own request (or a pack's
  /// autoExecute) runs right away unless the pack marks the action alwaysAsk; anyone else's waits for the approver's
  /// reaction on the posted request.
  /// Swift only: a pack call that throws (the host is down) is logged and answered with "`#-` 실행 못 했어요"; an
  /// approval created just before such a throw is finished as failed (TS pack calls cannot throw here).
  public func proposal(_ input: RespondInput, _ intent: ActionRecord) async -> OutPost {
    guard handles(intent.type) else { return OutPost(text: out(ApprovalText.notExecuted("-"))) }  // parse only yields packs' actions
    var created: Approval?
    do {
      // Already done (or running) in this thread: say so instead of a second attempt that fails its preflight.
      if let same = try await approvals.recentSame(intent.object, threadTs: input.threadTs) {
        log.write("approve", "#\(same.id)와 같은 요청이라 다시 보내지 않음: \(try await PackActions.describe(intent, pack: pack))")
        return OutPost(text: out(try await pack.alreadyDone(id: same.id, result: same.status == .done ? same.result : nil)))
      }
      let problems = try await pack.policy(intent)
      if !problems.isEmpty { return OutPost(text: out(ApprovalText.policyBlocked(problems))) }
      if let notReady = try await pack.notReady(intent) { return OutPost(text: out(notReady)) }
      let pre = try await pack.preflight(intent)
      let summary = try await PackActions.describe(intent, pack: pack)
      let draft = ApprovalDraft(
        intent: intent.object, summary: summary, amount: try await PackActions.amount(intent, pack: pack), channel: input.channel,
        threadTs: input.threadTs, requestMsgTs: input.messageTs, approvalMsgTs: "", requester: input.requester)
      // The owner asking is the approval: execute right away (same policy + preflight in execute()). A pack may run
      // anyone's request right away too (autoExecute). Swift only: an action the pack marks alwaysAsk (a remote run)
      // skips both and waits for the ✅ like anyone else's.
      if !(try await pack.alwaysAsk(intent)) {
        if jsStrictEquals(input.requester, approverUserId) { return try await runNow(draft, summary: summary) }
        if try await pack.autoExecute(intent) { return try await runNow(draft, summary: summary, why: "자동 실행으로 설정된 도구라") }
      }
      let a = try await approvals.create(draft)
      created = a
      let text = try await pack.approvalRequest(ApprovalRequestInput(id: a.id, requester: input.requester, action: intent, preflight: pre, dryRun: dryRun))
      return OutPost(text: out(text), approvalId: a.id)
    } catch {
      log.write("approve", "팩 호출 실패:", jsSlice(jsMessage(error), 0, 200))
      if let c = created, approvals.get(c.id)?.status == .pending { try? approvals.finish(c.id, status: .failed, result: jsMessage(error)) }
      return OutPost(text: out(ApprovalText.notExecuted("-")))
    }
  }

  private func runNow(_ draft: ApprovalDraft, summary: String, why: String = "소유자 요청이라") async throws -> OutPost {
    let auto = try await approvals.create(draft)  // approvalMsgTs "": never listed as pending, nothing to react to
    log.write("approve", "#\(auto.id) \(why) 바로 실행: \(summary)")
    return (try await execute(auto.id)) ?? OutPost(text: out(ApprovalText.notExecuted(auto.id)))
  }

  /// bind: the posted approval prompt's ts (reactions on THAT message count).
  @discardableResult
  public func bind(_ id: String, _ approvalMsgTs: String) throws -> Bool { try approvals.bindMessage(id, approvalMsgTs: approvalMsgTs) }

  /// decide: a pending approval from the reactions on its approval message. Only the approver's reactions count; the
  /// caller passes what Slack reports and code makes the decision. Store failures throw (the loop logs them).
  public func decide(_ id: String, _ reactions: [Reaction]) async throws -> OutPost? {
    guard let a = approvals.get(id), a.status == .pending else { return nil }
    let me = approverUserId
    func by(_ emoji: String) -> Bool {
      reactions.contains { r in jsStrictEquals(jsSplit(r.name, "::")[0], emoji) && r.users.contains { jsStrictEquals($0, me) } }
    }
    let c = pack.info.approvalControls
    if by(c.rejectEmoji) {
      if shadow { return shadowDecision(a, "거절(❌)") }
      return try approvals.reject(id) ? OutPost(text: out(ApprovalText.rejected(id))) : nil
    }
    if by(c.approveEmoji) { return try await execute(id) }
    if Double(clock.nowMs()) - a.createdAt > ttlMs {
      _ = try approvals.claimForExecution(id)  // marks expired
      return OutPost(text: out(ApprovalText.expired(id)))
    }
    return nil
  }

  /// Shadow: the would-be decision, recorded once per approval per process; the record is not touched.
  private func shadowDecision(_ a: Approval, _ decision: String) -> OutPost? {
    guard shadowLogged.insert(a.id).inserted else { return nil }
    let text = a.summary ?? JSONWriter.stringify(.object(a.intent))
    activity.record(ActivityEvent(kind: .action, channel: a.channel, threadTs: a.threadTs, status: "shadow", requester: a.requester, text: text, note: decision))
    log.write("approve", "#\(a.id) shadow 모드라 \(decision) 처리 안 함 (기록 그대로): \(text)")
    return OutPost(text: out(ApprovalText.shadowSkipped(a.id)))
  }

  /// execute: the single execution claim, the pack's run, the record and the activity line. Never retried: a
  /// run cut off mid-way (PackExecuteInterrupted) is finished as failed with ApprovalText.interrupted. Shadow: no claim,
  /// no pack call, no status change — the would-be execution is recorded once (shadowDecision).
  private func execute(_ id: String) async throws -> OutPost? {
    if shadow {
      guard let a = approvals.get(id) else { return nil }
      return shadowDecision(a, a.approvalMsgTs.isEmpty ? "바로 실행(주인 요청·자동)" : "승인(✅)")
    }
    guard let claimed = try approvals.claimForExecution(id) else { return nil }
    guard case let .claimed(a) = claimed else { return OutPost(text: out(ApprovalText.expired(id, again: false))) }
    let action = a.action
    var text = JSONWriter.stringify(.object(a.intent))
    if let action, let d = try? await PackActions.describe(action, pack: pack) { text = d }
    do {
      guard let action, handles(action.type) else { throw BotError("이 설치에는 \(jsToString(a.intent["type"])) 실행기가 없어요") }
      // A pack can become unusable after boot (S: a host that re-describes differently or refuses after a restart):
      // a definite "did not run", finished as failed like any other refusal.
      if let why = pack.unavailable { throw BotError("팩을 지금 쓸 수 없어서 실행하지 않았어요: \(why)") }
      let r = try await actions.run { try await pack.execute(action, id: id, dryRun: dryRun) }
      try approvals.finish(id, status: r.status, result: r.result)
      if let act = r.activity {
        activity.record(ActivityEvent(kind: .action, channel: a.channel, threadTs: a.threadTs, status: act.status, requester: a.requester, text: text, url: act.url))
      }
      return OutPost(text: out(r.text, at: "#\(id)"))
    } catch let e as PackExecuteInterrupted {
      try approvals.finishUnknown(id, result: e.jsMessage, at: clock.nowMs())
      activity.record(ActivityEvent(
        kind: .action, channel: a.channel, threadTs: a.threadTs, status: "failed", requester: a.requester, text: text, note: jsSlice(e.jsMessage, 0, 200),
        url: e.url))
      log.write("approve", "#\(id) 실행 중에 끊김 (\(e.reason)) — 다시 실행하지 않음")
      return OutPost(text: out(e.text ?? ApprovalText.interrupted(id), at: "#\(id)"))
    } catch {
      let msg = jsMessage(error)
      try approvals.finish(id, status: .failed, result: msg)
      activity.record(ActivityEvent(kind: .action, channel: a.channel, threadTs: a.threadTs, status: "failed", requester: a.requester, text: text, note: jsSlice(msg, 0, 200)))
      return OutPost(text: out(ApprovalText.failed(id, msg)))
    }
  }

  /// Swift only (plan §6): approvals still `executing` at boot were cut off mid-run (a crash, a takeover). Each is
  /// finished as failed — never re-run — and reported in its thread with ApprovalText.interrupted.
  public func finishInterrupted() throws -> [(approval: Approval, post: OutPost)] {
    var found: [(approval: Approval, post: OutPost)] = []
    for a in approvals.executing() {
      let e = PackExecuteInterrupted(reason: "봇이 실행 도중 다시 시작됨")
      try approvals.finishUnknown(a.id, result: e.jsMessage, at: clock.nowMs())
      let text = a.summary ?? JSONWriter.stringify(.object(a.intent))
      activity.record(ActivityEvent(kind: .action, channel: a.channel, threadTs: a.threadTs, status: "failed", requester: a.requester, text: text, note: jsSlice(e.jsMessage, 0, 200)))
      log.write("approve", "#\(a.id) 실행 도중 끊긴 기록 — 실패로 닫고 다시 실행하지 않음")
      found.append((a, OutPost(text: out(ApprovalText.interrupted(a.id)))))
    }
    return found
  }
}
