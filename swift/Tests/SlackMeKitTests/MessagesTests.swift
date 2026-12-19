// Ported from test/messages.test.ts (2 tests), plus every fixed text against the vectors.
import SlackMeTesting
import Testing

private let styleBanned = JSRegex(
  #"\*\*|(^|\s)\*[^*\s][^*\n]*\*(\s|$)|:(warning|lock|information_source|hourglass|no_entry|no_entry_sign|test_tube|x|white_check_mark): (실행|승인|거절)|[•—!]"#, "m")

@Suite("messages")
struct MessagesTests {
  // approval follow-ups: plain lines with the request number; numbered policy reasons
  @Test("approval follow-ups: plain lines with the request number; numbered policy reasons")
  func approvalFollowUps() {
    #expect(ApprovalText.policyBlocked(["하루 한도 초과", "허용 목록에 없음."]) == "정책에 걸려서 실행 못 해요\n1) 하루 한도 초과\n2) 허용 목록에 없음")
    #expect(ApprovalText.policyBlocked(["한도 초과."]) == "정책에 걸려서 실행 못 해요 한도 초과")
    #expect(ApprovalText.rejected("a1b2c3d4") == "`#a1b2c3d4` 취소했어요 실행 안 해요")
    #expect(ApprovalText.expired("1") == "`#1` 승인 시간 지나서 취소됐어요 필요하면 다시 요청해 주세요")
    #expect(ApprovalText.expired("1", again: false) == "`#1` 승인 시간 지나서 취소됐어요")
    #expect(ApprovalText.notExecuted("1") == "`#1` 실행 못 했어요")
    for t in [ApprovalText.rejected("1"), ApprovalText.expired("1"), ApprovalText.failed("1", "request timed out."), AnswerText.error] {
      #expect(!styleBanned.test(t), "\(t)")
    }
    #expect(ApprovalText.failed("1", "request timed out.") == "`#1` 실행 못 했어요 request timed out")
  }

  // review summary: important first with a plain word, at most 5 numbered lines, the control last
  @Test("review summary: important first with a plain word, at most 5 numbered lines, the control last")
  func reviewSummaryOrder() {
    func f(_ s: Severity, _ i: Int) -> SummaryInput.Finding { .init(severity: s, titleKo: "이슈 \(i).", path: "src/app/a\(i).ts", line: i) }
    let findings = [f(.minor, 1), f(.major, 2), f(.blocking, 3), f(.major, 4), f(.minor, 5), f(.major, 6), f(.minor, 7)]
    let control = ReviewText.control(.COMMENT, approveEmoji: "white_check_mark", rejectEmoji: "x", ttlHours: 24)
    let s = reviewSummary(.init(number: 7, findings: findings, openRaised: 1, resolved: ["로그 정리"], cleanLead: "", pageUrl: "https://example.com/review", control: control))
    let lines = jsSplit(s, "\n")
    #expect(lines[0] == "#7 봤는데 실질적인 이슈 7개 있어요")
    #expect(lines[1] == "1) 이슈 3 · 중요 (`src/app/a3.ts:3`)")
    #expect(lines.filter { JSRegex(#"^\d\) "#).test($0) }.count == 5)
    #expect(lines.contains("외 2개는 리뷰 페이지에 있어요") && lines.contains("전에 단 지적 1개도 아직 남아 있어요"))
    #expect(lines.last == "제가 :white_check_mark: 누르면 GitHub에 라인 코멘트로 올라가요 :x:면 안 올리고 24시간 지나면 만료돼요")
    #expect(!styleBanned.test(JSRegex(":white_check_mark:|:x:", "g").replace(s, with: "")))
    #expect(reviewSummary(.init(number: 7, findings: findings, openRaised: 0, resolved: [], cleanLead: "", control: "")).contains("\n외 2개"))
    #expect(reviewSummary(.init(number: 5, findings: [], openRaised: 0, resolved: [], cleanLead: "변경이 작고 테스트가 있어요", control: "")) == "#5 봤는데 문제없어 보여요\n변경이 작고 테스트가 있어요")
    #expect(ReviewText.approved("https://github.com/example-org/example-repo/pull/7#r") == "GitHub에서 승인 드렸습니다 https://github.com/example-org/example-repo/pull/7#r")
  }

  @Test("every fixed text byte-identical to TS (vectors)")
  func vectors() throws {
    func a(_ v: Vector, _ i: Int) -> JSONValue? { v.input.arrayValue.flatMap { i < $0.count ? $0[i] : nil } }
    func s(_ v: Vector, _ i: Int) -> String? { a(v, i)?.stringValue }
    func n(_ v: Vector, _ i: Int) -> Int { a(v, i)?.intValue ?? 0 }
    let bad = Vectors.check(try Vectors.load("messages")) { v in
      let out: String
      switch v.fn {
      case "noDot": out = noDot(s(v, 0)!)
      case "emo": out = emo(s(v, 0)!)
      case "tick": out = tick(s(v, 0)!)
      case "approvalText.policyBlocked": out = ApprovalText.policyBlocked((a(v, 0)?.arrayValue ?? []).compactMap(\.stringValue))
      case "approvalText.notExecuted": out = ApprovalText.notExecuted(s(v, 0)!)
      case "approvalText.rejected": out = ApprovalText.rejected(s(v, 0)!)
      case "approvalText.expired": out = ApprovalText.expired(s(v, 0)!, again: a(v, 1)?.boolValue ?? true)
      case "approvalText.failed": out = ApprovalText.failed(s(v, 0)!, s(v, 1)!)
      case "answerText.error": out = AnswerText.error
      case "answerText.reviewDeclined": out = AnswerText.reviewDeclined(s(v, 0)!)
      case "reviewSummary":
        let r = RecordReader(a(v, 0)!)
        let findings = (r.o["findings"]?.arrayValue ?? []).map { f in
          let x = RecordReader(f)
          return SummaryInput.Finding(severity: Severity(rawValue: x.string("severity"))!, titleKo: x.string("titleKo"), path: x.string("path"), line: x.optInt("line"))
        }
        out = reviewSummary(.init(number: r.int("number"), findings: findings, openRaised: r.int("openRaised"), resolved: r.strings("resolved"), cleanLead: r.string("cleanLead"), pageUrl: r.optString("pageUrl"), control: r.string("control")))
      case "reviewText.control":
        let c = RecordReader(a(v, 1)!)
        out = ReviewText.control(ReviewEvent(rawValue: s(v, 0)!)!, approveEmoji: c.string("approveEmoji"), rejectEmoji: c.string("rejectEmoji"), ttlHours: c.number("ttlHours"))
      case "reviewText.notPosting": out = ReviewText.notPosting(s(v, 0)!)
      case "reviewText.alreadyOnGithub": out = ReviewText.alreadyOnGithub(s(v, 0))
      case "reviewText.sameCommitPosted": out = ReviewText.sameCommitPosted(n(v, 0), s(v, 1))
      case "reviewText.approved": out = ReviewText.approved(s(v, 0))
      case "reviewText.commented": out = ReviewText.commented(n(v, 0), s(v, 1), movedToBody: a(v, 2)?.boolValue)
      case "reviewText.sameCommitReviewed":
        let prior = RecordReader(a(v, 2)!)
        out = ReviewText.sameCommitReviewed(n(v, 0), s(v, 1)!, posted: prior.bool("posted"), url: prior.optString("url"), page: s(v, 3))
      case "reviewText.postFailed": out = ReviewText.postFailed
      case "reviewText.interruptedTwice": out = ReviewText.interruptedTwice(n(v, 0))
      case "reviewText.failed": out = ReviewText.failed(n(v, 0), s(v, 1)!)
      case "reviewText.internalError": out = ReviewText.internalError
      case "reviewText.expired": out = ReviewText.expired(n(v, 0))
      case "reviewText.rejected": out = ReviewText.rejected(n(v, 0))
      case "reviewText.leakBlocked": out = ReviewText.leakBlocked(n(v, 0))
      case "reviewText.skipped": out = ReviewText.skipped(s(v, 0)!)
      default: throw BotError("unknown fn \(v.fn)")
      }
      return .string(out)
    }
    #expect(bad.isEmpty, "\(bad.map(\.description).joined(separator: "\n"))")
  }
}
