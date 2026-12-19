/// messages.ts: every fixed Slack text the bot posts, in the owner's voice. Byte-identical to TS (vectors).

/// `emo(name)` → ":name:".
public func emo(_ name: String) -> String { ":\(name):" }
/// `tick(s)` → "`s`".
public func tick(_ s: String) -> String { "`\(s)`" }
/// `noDot(s)`: trimmed, trailing "." / "。" removed.
public func noDot(_ s: String) -> String { trailingDots.replace(jsTrim(s), with: "") }
private let trailingDots = JSRegex("[.。]+$")

/// The approval flow's own texts (core.ts), for any pack action: `#id` is the approval.
public enum ApprovalText {
  public static func policyBlocked(_ problems: [String]) -> String {
    problems.count == 1
      ? "정책에 걸려서 실행 못 해요 \(noDot(problems[0]))"
      : (["정책에 걸려서 실행 못 해요"] + problems.enumerated().map { "\($0.offset + 1)) \(noDot($0.element))" }).joined(separator: "\n")
  }
  public static func notExecuted(_ id: String) -> String { "\(tick("#\(id)")) 실행 못 했어요" }
  public static func rejected(_ id: String) -> String { "\(tick("#\(id)")) 취소했어요 실행 안 해요" }
  public static func expired(_ id: String, again: Bool = true) -> String {
    "\(tick("#\(id)")) 승인 시간 지나서 취소됐어요\(again ? " 필요하면 다시 요청해 주세요" : "")"
  }
  public static func failed(_ id: String, _ msg: String) -> String { "\(tick("#\(id)")) 실행 못 했어요 \(noDot(msg))" }
  /// Swift only (plan §6): the run was cut off mid-execute, so whether it happened is unknown (PackExecuteInterrupted,
  /// or a record still `executing` at boot). Never re-run.
  public static func interrupted(_ id: String) -> String { "\(tick("#\(id)")) 실행 중에 끊겨서 결과를 몰라요 직접 확인해 주세요" }
  /// Swift only (wave 2): in shadow an approved, rejected or owner-requested action never reaches the pack and its record
  /// is left as it is; this goes to state/shadow.log (through post()) in place of the decision's own text.
  public static func shadowSkipped(_ id: String) -> String { "\(tick("#\(id)")) shadow 모드라 실행 안 했어요" }
}

public enum AnswerText {
  public static let error = "답변을 못 만들었어요 잠시 후에 다시 불러 주세요"
  /// review.ts enqueue reasons are already in his voice; only the period goes.
  public static func reviewDeclined(_ reason: String) -> String { noDot(reason) }
}

public enum Severity: String, Sendable, CaseIterable {
  case blocking, major, minor
  var word: String {
    switch self {
    case .blocking: " · 중요"
    case .major: ""
    case .minor: " · 사소"
    }
  }
  var rank: Int {
    switch self {
    case .blocking: 0
    case .major: 1
    case .minor: 2
    }
  }
}

/// messages.ts SummaryInput.
public struct SummaryInput: Sendable {
  public struct Finding: Sendable {
    public var severity: Severity
    public var titleKo: String
    public var path: String
    public var line: Int?
    public init(severity: Severity, titleKo: String, path: String, line: Int? = nil) {
      self.severity = severity
      self.titleKo = titleKo
      self.path = path
      self.line = line
    }
  }
  public var number: Int
  public var findings: [Finding]
  /// Already-raised points still in the diff.
  public var openRaised: Int
  /// Titles of earlier points this commit fixes.
  public var resolved: [String]
  /// Why a clean review is fine (the review's own summary), may be "".
  public var cleanLead: String
  public var pageUrl: String?
  /// The last line: the ✅/❌ line, a "not posted" line, or "".
  public var control: String
  public init(number: Int, findings: [Finding], openRaised: Int, resolved: [String], cleanLead: String, pageUrl: String? = nil, control: String) {
    self.number = number
    self.findings = findings
    self.openRaised = openRaised
    self.resolved = resolved
    self.cleanLead = cleanLead
    self.pageUrl = pageUrl
    self.control = control
  }
}

/// messages.ts reviewSummary.
public func reviewSummary(_ s: SummaryInput) -> String {
  let n = s.findings.count
  let head = n > 0
    ? "#\(s.number) 봤는데 실질적인 이슈 \(n)개 있어요"
    : s.openRaised > 0 ? "#\(s.number) 봤는데 새로 찾은 건 없고 전에 단 지적 \(s.openRaised)개가 아직 남아 있어요" : "#\(s.number) 봤는데 문제없어 보여요"
  let sorted = s.findings.jsSorted { Double($0.severity.rank - $1.severity.rank) }
  let items = sorted.prefix(5).enumerated().map { i, f in
    "\(i + 1)) \(noDot(f.titleKo))\(f.severity.word) (\(tick("\(f.path)\(f.line.map { $0 != 0 ? ":\($0)" : "" } ?? "")")))"
  }
  let more = n > 5 ? [(s.pageUrl ?? "").isEmpty ? "외 \(n - 5)개" : "외 \(n - 5)개는 리뷰 페이지에 있어요"] : []
  var lines = [head]
  if n == 0 && s.openRaised == 0 && !s.cleanLead.isEmpty { lines.append(s.cleanLead) }
  lines += items
  lines += more
  if n > 0 && s.openRaised > 0 { lines.append("전에 단 지적 \(s.openRaised)개도 아직 남아 있어요") }
  if !s.resolved.isEmpty { lines.append("지난 리뷰 지적 \(s.resolved.count)개는 고쳐졌어요 (\(s.resolved.prefix(2).joined(separator: " / ")))") }
  if let p = s.pageUrl, !p.isEmpty { lines.append("리뷰 페이지 \(p)") }
  lines.append(s.control)
  return lines.filter { !$0.isEmpty }.joined(separator: "\n")
}

public enum ReviewEvent: String, Sendable { case APPROVE, COMMENT }

public enum ReviewText {
  public static func control(_ event: ReviewEvent, approveEmoji: String, rejectEmoji: String, ttlHours: Double) -> String {
    "제가 \(emo(approveEmoji)) 누르면 \(event == .APPROVE ? "GitHub에서 승인돼요" : "GitHub에 라인 코멘트로 올라가요") \(emo(rejectEmoji))면 안 올리고 \(jsNumberToString(ttlHours))시간 지나면 만료돼요"
  }
  public static func notPosting(_ blockers: String) -> String { "GitHub엔 안 올려요 (\(noDot(blockers)))" }
  public static func alreadyOnGithub(_ url: String? = nil) -> String { "이 커밋 리뷰는 이미 GitHub에 올라가 있어요\(sp(url))" }
  public static func sameCommitPosted(_ n: Int, _ url: String? = nil) -> String { "#\(n)은 같은 커밋으로 이미 GitHub에 올렸어요\(sp(url))" }
  public static func sameCommitReviewed(_ n: Int, _ sha7: String, posted: Bool, url: String? = nil, page: String? = nil) -> String {
    (["#\(n)은 같은 커밋(\(tick(sha7)))으로 이미 리뷰했어요 \(posted ? "GitHub에도 올라가 있어요\(sp(url))" : "앞 스레드에서 승인 기다리는 중이에요")"]
      + (page.flatMap { $0.isEmpty ? nil : ["리뷰 페이지 \($0)"] } ?? [])).joined(separator: "\n")
  }
  public static func approved(_ url: String? = nil) -> String { "GitHub에서 승인 드렸습니다\(sp(url))" }
  public static func commented(_ count: Int, _ url: String? = nil, movedToBody: Bool? = nil) -> String {
    "GitHub에 코멘트 \(count)개 올렸어요\(movedToBody == true ? " (라인 위치가 거부돼서 본문에 모았어요)" : "")\(sp(url))"
  }
  public static let postFailed = "GitHub에 리뷰를 못 올렸어요 확인이 필요해요"
  public static func interruptedTwice(_ n: Int) -> String { "#\(n) 리뷰가 두 번 중간에 끊겼어요 다시 요청해 주세요" }
  public static func failed(_ n: Int, _ why: String) -> String { "#\(n) 리뷰를 끝내지 못했어요 \(noDot(why))" }
  public static let internalError = "중간에 오류가 났어요"
  public static func expired(_ n: Int) -> String { "#\(n) 리뷰 게시는 승인 시간 지나서 취소됐어요 필요하면 다시 요청해 주세요" }
  public static func rejected(_ n: Int) -> String { "넵 #\(n) 리뷰는 GitHub에 안 올릴게요" }
  public static func leakBlocked(_ n: Int) -> String { "#\(n) 리뷰 결과에 민감해 보이는 게 있어서 여기엔 안 올렸어요" }
  public static func skipped(_ s: String) -> String { noDot(s) }

  /// `${url ? ` ${url}` : ""}`.
  private static func sp(_ url: String?) -> String { url.flatMap { $0.isEmpty ? nil : " \($0)" } ?? "" }
}
