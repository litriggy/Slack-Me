import assert from "node:assert/strict";
import test from "node:test";
import { answerText, approvalText, reviewSummary, reviewText } from "../src/messages.ts";

const STYLE_BANNED = /\*\*|(^|\s)\*[^*\s][^*\n]*\*(\s|$)|:(warning|lock|information_source|hourglass|no_entry|no_entry_sign|test_tube|x|white_check_mark): (실행|승인|거절)|[•—!]/m;

test("approval follow-ups: plain lines with the request number; numbered policy reasons", () => {
  assert.equal(approvalText.policyBlocked(["하루 한도 초과", "허용 목록에 없음."]), "정책에 걸려서 실행 못 해요\n1) 하루 한도 초과\n2) 허용 목록에 없음");
  assert.equal(approvalText.policyBlocked(["한도 초과."]), "정책에 걸려서 실행 못 해요 한도 초과");
  assert.equal(approvalText.rejected("a1b2c3d4"), "`#a1b2c3d4` 취소했어요 실행 안 해요");
  assert.equal(approvalText.expired("1"), "`#1` 승인 시간 지나서 취소됐어요 필요하면 다시 요청해 주세요");
  assert.equal(approvalText.expired("1", false), "`#1` 승인 시간 지나서 취소됐어요");
  assert.equal(approvalText.notExecuted("1"), "`#1` 실행 못 했어요");
  for (const t of [approvalText.rejected("1"), approvalText.expired("1"), approvalText.failed("1", "request timed out."), answerText.error]) assert.doesNotMatch(t, STYLE_BANNED, t);
  assert.equal(approvalText.failed("1", "request timed out."), "`#1` 실행 못 했어요 request timed out");
});

test("review summary: important first with a plain word, at most 5 numbered lines, the control last", () => {
  const f = (severity: "blocking" | "major" | "minor", i: number) => ({ severity, titleKo: `이슈 ${i}.`, path: `src/app/a${i}.ts`, line: i });
  const findings = [f("minor", 1), f("major", 2), f("blocking", 3), f("major", 4), f("minor", 5), f("major", 6), f("minor", 7)];
  const control = reviewText.control("COMMENT", { approveEmoji: "white_check_mark", rejectEmoji: "x", ttlHours: 24 });
  const s = reviewSummary({ number: 7, findings, openRaised: 1, resolved: ["로그 정리"], cleanLead: "", pageUrl: "https://example.com/review", control });
  const lines = s.split("\n");
  assert.equal(lines[0], "#7 봤는데 실질적인 이슈 7개 있어요");
  assert.equal(lines[1], "1) 이슈 3 · 중요 (`src/app/a3.ts:3`)");
  assert.equal(lines.filter((l) => /^\d\) /.test(l)).length, 5);
  assert.ok(lines.includes("외 2개는 리뷰 페이지에 있어요") && lines.includes("전에 단 지적 1개도 아직 남아 있어요"));
  assert.equal(lines.at(-1), "제가 :white_check_mark: 누르면 GitHub에 라인 코멘트로 올라가요 :x:면 안 올리고 24시간 지나면 만료돼요");
  assert.doesNotMatch(s.replace(/:white_check_mark:|:x:/g, ""), STYLE_BANNED);
  assert.ok(reviewSummary({ number: 7, findings, openRaised: 0, resolved: [], cleanLead: "", control: "" }).includes("\n외 2개"));
  assert.equal(reviewSummary({ number: 5, findings: [], openRaised: 0, resolved: [], cleanLead: "변경이 작고 테스트가 있어요", control: "" }), "#5 봤는데 문제없어 보여요\n변경이 작고 테스트가 있어요");
  assert.equal(reviewText.approved("https://github.com/example-org/example-repo/pull/7#r"), "GitHub에서 승인 드렸습니다 https://github.com/example-org/example-repo/pull/7#r");
});
