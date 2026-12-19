// answer.ts: reading the answering model's output, the last pass on the reply's form, markdown → Slack mrkdwn.
// parseAnswer runs in two steps: the tags (pure, `Answer.tags`), then each <action> object — a pr_review is checked
// here against the TS zod schema (same issue texts), every other type goes to the pack's parseAction (it crosses a
// process boundary in Swift, so this step is async). Byte-identical to TS (vectors: core-answer).
import SlackMeKit

/// A pull-request review the answer asked for (AnswerParsed.review: `{repo, number, rerun?}`).
public struct ReviewAsk: Sendable, Equatable {
  public var repo: String
  public var number: Int
  /// "다시 돌려": present (true) only when asked to run again.
  public var rerun: Bool
  public init(repo: String, number: Int, rerun: Bool = false) {
    self.repo = repo
    self.number = number
    self.rerun = rerun
  }
  /// As TS builds it: `{ repo, number, ...(rerun ? { rerun: true } : {}) }`.
  public var json: JSONValue {
    var o: JSObject = ["repo": .string(repo), "number": .number(Double(number))]
    if rerun { o["rerun"] = true }
    return .object(o)
  }
}

/// answer.ts AnswerParsed.
public struct AnswerParsed: Sendable, Equatable {
  public var skip: Bool
  public var reply: String
  /// Every pack action, in order (at most Answer.maxActions); nil when there are none.
  public var intents: [ActionRecord]?
  public var review: ReviewAsk?
  public var intentError: String?
  public init(skip: Bool, reply: String, intents: [ActionRecord]? = nil, review: ReviewAsk? = nil, intentError: String? = nil) {
    self.skip = skip
    self.reply = reply
    self.intents = intents
    self.review = review
    self.intentError = intentError
  }
  /// The first pack action (TS keeps it for callers that handle one).
  public var intent: ActionRecord? { intents?.first }
  /// The TS object as JSON.stringify prints it: skip, reply, intent?, intents?, review?, intentError?.
  public var json: JSONValue {
    var o: JSObject = ["skip": .bool(skip), "reply": .string(reply)]
    if let intents, let first = intents.first {
      o["intent"] = first.json
      o["intents"] = .array(intents.map(\.json))
    }
    if let review { o["review"] = review.json }
    if let intentError { o["intentError"] = .string(intentError) }
    return .object(o)
  }
}

/// parseAnswer's first step: what the tags say.
public struct AnswerTags: Sendable, Equatable {
  /// A skip: `<skip/>` without `<reply>`, or no action and nothing left but quotes, backticks or markup.
  public var skip: Bool
  public var reply: String
  /// Each <action> body, trimmed, empty ones dropped (all of them: the action step takes the first maxActions).
  public var actionRaws: [String]
  public init(skip: Bool, reply: String, actionRaws: [String] = []) {
    self.skip = skip
    self.reply = reply
    self.actionRaws = actionRaws
  }
}

public enum Answer {
  /// MAX_ACTIONS: pack actions one answer may carry (a request for five things is five actions).
  public static let maxActions = 10

  private static let skipSlash = JSRegex(#"<skip\s*\/>"#)
  private static let replyOpen = JSRegex("<reply>")
  private static let replyBlock = JSRegex(#"<reply>([\s\S]*?)<\/reply>"#)
  private static let actionBlocks = JSRegex(#"<action>[\s\S]*?<\/action>"#, "g")
  private static let actionBodies = JSRegex(#"<action>([\s\S]*?)<\/action>"#, "g")
  /// SKIP_TAG: the tag is never posted (the model sometimes wraps it or echoes it in a sentence).
  private static let skipTag = JSRegex(#"<\s*skip\s*\/?\s*>"#, "gi")
  private static let markupOnly = JSRegex(#"[\s`"'*_~.]"#, "g")

  /// Step 1 (pure): skip, the reply text and the raw <action> bodies.
  public static func tags(_ raw: String) -> AnswerTags {
    if skipSlash.test(raw) && !replyOpen.test(raw) { return AnswerTags(skip: true, reply: "") }
    let inner = replyBlock.exec(raw)?[1] ?? actionBlocks.replace(raw, with: "")
    let reply = jsTrim(skipTag.replace(inner, with: ""))
    let actionRaws = actionBodies.allMatches(in: raw).map { jsTrim($0[1] ?? "") }.filter { !$0.isEmpty }
    // Nothing left but quotes, backticks or markup: that was a skip.
    if actionRaws.isEmpty && markupOnly.replace(reply, with: "").isEmpty { return AnswerTags(skip: true, reply: "") }
    return AnswerTags(skip: false, reply: reply, actionRaws: actionRaws)
  }

  /// parseAnswer: the tags, then each <action> — a pr_review through the schema, every other type through the pack
  /// (PackActions.parse: the pack that declares the type, else the core's refusal). A body that is not JSON, or a pack
  /// call that throws, counts as "action JSON 파싱 실패" (TS: one try around JSON.parse and parsePackAction).
  public static func parse(_ raw: String, pack: any Pack) async -> AnswerParsed {
    let t = tags(raw)
    if t.skip { return AnswerParsed(skip: true, reply: "") }
    if t.actionRaws.isEmpty { return AnswerParsed(skip: false, reply: t.reply) }
    var intents: [ActionRecord] = []
    var errors: [String] = []
    var review: ReviewAsk?
    for actionRaw in t.actionRaws.prefix(maxActions) {
      guard let obj = try? JSONParser.parse(actionRaw) else {
        errors.append("action JSON 파싱 실패")
        continue
      }
      if obj["type"] == .string("pr_review") {
        switch reviewRequest(obj) {
        case let .success(r): if review == nil { review = r }
        case let .failure(e): errors.append(e.message)
        }
        continue
      }
      // Every other type belongs to a pack, or is refused. A non-object reads like JS (`obj?.type` undefined).
      do {
        switch try await PackActions.parse(obj.objectValue ?? JSObject(), pack: pack) {
        case let .ok(a): intents.append(a)
        case let .failed(e): errors.append(e)
        }
      } catch {
        errors.append("action JSON 파싱 실패")
      }
    }
    if t.actionRaws.count > maxActions { errors.append("action \(t.actionRaws.count)개 중 앞 \(maxActions)개만 처리") }
    return AnswerParsed(
      skip: false, reply: t.reply, intents: intents.isEmpty ? nil : intents, review: review,
      intentError: errors.isEmpty ? nil : errors.joined(separator: " | "))
  }

  // MARK: ReviewRequestSchema (zod v4: issue texts `${path}: ${message}` joined by "; ")

  public struct SchemaError: Error, Sendable, Equatable {
    public var message: String
  }

  private static let repoRe = JSRegex(#"^[A-Za-z0-9._-]+\/[A-Za-z0-9._-]+$"#)
  private static let maxSafe = 9_007_199_254_740_991.0

  /// `ReviewRequestSchema.safeParse(obj)` for an object whose type is "pr_review": repo `owner/name`,
  /// number `z.coerce.number().int().positive()`, rerun `true` or "true" (anything else: not a rerun).
  public static func reviewRequest(_ obj: JSONValue) -> Result<ReviewAsk, SchemaError> {
    var issues: [String] = []
    var repo = ""
    switch obj["repo"] {
    case let .string(s)?:
      repo = s
      if !repoRe.test(s) { issues.append("repo: repo는 owner/name 형식") }
    case nil: issues.append("repo: Invalid input: expected string, received undefined")
    case let v?: issues.append("repo: Invalid input: expected string, received \(v.zodTypeName)")
    }
    // z.coerce.number(): Number(input) first (undefined → NaN).
    let n = jsToNumber(obj["number"])
    if n.isNaN {
      issues.append("number: Invalid input: expected number, received NaN")
    } else if !n.isFinite {
      issues.append("number: Invalid input: expected number, received \(n < 0 ? "-Infinity" : "Infinity")")
    } else if n.rounded(.towardZero) != n {
      issues.append("number: Invalid input: expected int, received number")  // zod aborts the remaining checks
    } else {
      if n > maxSafe {
        issues.append("number: Too big: expected int to be <=\(jsNumberToString(maxSafe))")
      } else if n < -maxSafe {
        issues.append("number: Too small: expected int to be >=\(jsNumberToString(-maxSafe))")
      }
      if !(n > 0) { issues.append("number: Too small: expected number to be >0") }
    }
    if !issues.isEmpty { return .failure(SchemaError(message: issues.joined(separator: "; "))) }
    let rerun = obj["rerun"] == .bool(true) || obj["rerun"] == .string("true")
    return .success(ReviewAsk(repo: repo, number: Int(n), rerun: rerun))
  }

  // MARK: form

  private static let internalTags = JSRegex(#"<\/?(?:reply|action)>|<\s*skip\s*\/?\s*>"#, "gi")
  private static let bold = JSRegex(#"\*\*(.+?)\*\*"#, "g")
  private static let footerLine = JSRegex(#"^\s*(근거\s*:|더 자세히|궁금한 (점|거|게) 있으(면|시면))"#)
  private static let bangs = JSRegex("!{2,}", "g")
  private static let blankRuns = JSRegex(#"\n{3,}"#, "g")

  /// styleGuard: the last pass on the reply's form, in code (the prompt asks for it; this holds if the model forgets):
  /// no internal tags, no bold, no "근거:" line, no closing offer, no "!!". Lists and line breaks are left alone.
  public static func styleGuard(_ s: String) -> String {
    let untagged = bold.replace(internalTags.replace(s, with: ""), with: "$1")
    let kept = jsSplit(untagged, "\n").filter { !footerLine.test($0) }.joined(separator: "\n")
    return jsTrim(blankRuns.replace(bangs.replace(kept, with: "!"), with: "\n\n"))
  }

  private static let heading = JSRegex(#"^#{1,6}\s+(.+)$"#, "gm")
  private static let mdLink = JSRegex(#"\[([^\]]+)\]\((https?:[^)]+)\)"#, "g")

  /// toMrkdwn: markdown → Slack mrkdwn for the common cases Claude still emits.
  public static func toMrkdwn(_ s: String) -> String {
    mdLink.replace(bold.replace(heading.replace(s, with: "*$1*"), with: "*$1*"), with: "<$2|$1>")
  }

  private static let basisLine = JSRegex(#"^\s*_?\*?기준:.*$"#, "gm")

  /// The reply body Core posts (core.ts:231): old "기준: repo@sha" footers dropped, styleGuard, trailing space cut.
  public static func replyBody(_ reply: String) -> String {
    jsTrimEnd(styleGuard(basisLine.replace(reply, with: "")))
  }
}
