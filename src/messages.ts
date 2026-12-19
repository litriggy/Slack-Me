/**
 * Every fixed Slack text the bot posts, in the owner's voice: short plain lines, no bold, no icon emoji, no "•"/"—"/
 * "!", 해요체 (합니다체 only for a formal report such as "승인 드렸습니다"). Facts stay verbatim and code-made: PR
 * numbers, counts, `file:line`, links, `#id`. ✅/❌ are the real controls, so they are the CONFIGURED approve/reject
 * emoji. No visible bot marker: posts are recognised via posted.ts. A pack's action texts live in the pack;
 * scope.ts REFUSAL_* come from the config (or a pack) and are not here.
 */
export const emo = (name: string) => `:${name}:`;
export const tick = (s: string) => `\`${s}\``;
export const noDot = (s: string) => s.trim().replace(/[.。]+$/, "");

/** The approval flow's own texts (core.ts), for any pack action: `#id` is the approval. */
export const approvalText = {
  policyBlocked: (problems: string[]) =>
    problems.length === 1 ? `정책에 걸려서 실행 못 해요 ${noDot(problems[0])}` : [`정책에 걸려서 실행 못 해요`, ...problems.map((p, i) => `${i + 1}) ${noDot(p)}`)].join("\n"),
  notExecuted: (id: string) => `${tick(`#${id}`)} 실행 못 했어요`,
  rejected: (id: string) => `${tick(`#${id}`)} 취소했어요 실행 안 해요`,
  expired: (id: string, again = true) => `${tick(`#${id}`)} 승인 시간 지나서 취소됐어요${again ? " 필요하면 다시 요청해 주세요" : ""}`,
  failed: (id: string, msg: string) => `${tick(`#${id}`)} 실행 못 했어요 ${noDot(msg)}`,
  /**
   * Wave 2 (the Swift bot's ApprovalText.shadowSkipped): in shadow an approved, rejected or owner-requested action never
   * reaches the pack and its record is left as it is; this goes to state/shadow.log (through post()) in place of the
   * decision's own text.
   */
  shadowSkipped: (id: string) => `${tick(`#${id}`)} shadow 모드라 실행 안 했어요`,
};

export const answerText = {
  error: "답변을 못 만들었어요 잠시 후에 다시 불러 주세요",
  /** review.ts enqueue reasons are already in his voice; only the period goes. */
  reviewDeclined: (reason: string) => noDot(reason),
};

// ---------------------------------------------------------------- PR reviews

export type Severity = "blocking" | "major" | "minor";
const WORD: Record<Severity, string> = { blocking: " · 중요", major: "", minor: " · 사소" };
const RANK: Record<Severity, number> = { blocking: 0, major: 1, minor: 2 };

export interface SummaryInput {
  number: number;
  findings: { severity: Severity; titleKo: string; path: string; line?: number }[];
  openRaised: number; // already-raised points still in the diff
  resolved: string[]; // titles of earlier points this commit fixes
  cleanLead: string; // why a clean review is fine (the review's own summary), may be ""
  pageUrl?: string;
  control: string; // the last line: the ✅/❌ line, a "not posted" line, or ""
}

export function reviewSummary(s: SummaryInput): string {
  const n = s.findings.length;
  const head = n
    ? `#${s.number} 봤는데 실질적인 이슈 ${n}개 있어요`
    : s.openRaised
      ? `#${s.number} 봤는데 새로 찾은 건 없고 전에 단 지적 ${s.openRaised}개가 아직 남아 있어요`
      : `#${s.number} 봤는데 문제없어 보여요`;
  const sorted = [...s.findings].sort((a, b) => RANK[a.severity] - RANK[b.severity]);
  const items = sorted.slice(0, 5).map((f, i) => `${i + 1}) ${noDot(f.titleKo)}${WORD[f.severity]} (${tick(`${f.path}${f.line ? `:${f.line}` : ""}`)})`);
  const more = n > 5 ? [s.pageUrl ? `외 ${n - 5}개는 리뷰 페이지에 있어요` : `외 ${n - 5}개`] : [];
  const lines = [
    head,
    ...(n || s.openRaised ? [] : s.cleanLead ? [s.cleanLead] : []),
    ...items,
    ...more,
    ...(n && s.openRaised ? [`전에 단 지적 ${s.openRaised}개도 아직 남아 있어요`] : []),
    ...(s.resolved.length ? [`지난 리뷰 지적 ${s.resolved.length}개는 고쳐졌어요 (${s.resolved.slice(0, 2).join(" / ")})`] : []),
    ...(s.pageUrl ? [`리뷰 페이지 ${s.pageUrl}`] : []),
    s.control,
  ];
  return lines.filter(Boolean).join("\n");
}

export const reviewText = {
  control: (event: "APPROVE" | "COMMENT", c: { approveEmoji: string; rejectEmoji: string; ttlHours: number }) =>
    `제가 ${emo(c.approveEmoji)} 누르면 ${event === "APPROVE" ? "GitHub에서 승인돼요" : "GitHub에 라인 코멘트로 올라가요"} ${emo(c.rejectEmoji)}면 안 올리고 ${c.ttlHours}시간 지나면 만료돼요`,
  notPosting: (blockers: string) => `GitHub엔 안 올려요 (${noDot(blockers)})`,
  alreadyOnGithub: (url?: string) => `이 커밋 리뷰는 이미 GitHub에 올라가 있어요${url ? ` ${url}` : ""}`,
  sameCommitPosted: (n: number, url?: string) => `#${n}은 같은 커밋으로 이미 GitHub에 올렸어요${url ? ` ${url}` : ""}`,
  sameCommitReviewed: (n: number, sha7: string, prior: { posted: boolean; url?: string }, page?: string) =>
    [
      `#${n}은 같은 커밋(${tick(sha7)})으로 이미 리뷰했어요 ${prior.posted ? `GitHub에도 올라가 있어요${prior.url ? ` ${prior.url}` : ""}` : "앞 스레드에서 승인 기다리는 중이에요"}`,
      ...(page ? [`리뷰 페이지 ${page}`] : []),
    ].join("\n"),
  approved: (url?: string) => `GitHub에서 승인 드렸습니다${url ? ` ${url}` : ""}`,
  commented: (count: number, url?: string, movedToBody?: boolean) =>
    `GitHub에 코멘트 ${count}개 올렸어요${movedToBody ? " (라인 위치가 거부돼서 본문에 모았어요)" : ""}${url ? ` ${url}` : ""}`,
  postFailed: "GitHub에 리뷰를 못 올렸어요 확인이 필요해요",
  interruptedTwice: (n: number) => `#${n} 리뷰가 두 번 중간에 끊겼어요 다시 요청해 주세요`,
  failed: (n: number, why: string) => `#${n} 리뷰를 끝내지 못했어요 ${noDot(why)}`,
  internalError: "중간에 오류가 났어요",
  expired: (n: number) => `#${n} 리뷰 게시는 승인 시간 지나서 취소됐어요 필요하면 다시 요청해 주세요`,
  rejected: (n: number) => `넵 #${n} 리뷰는 GitHub에 안 올릴게요`,
  leakBlocked: (n: number) => `#${n} 리뷰 결과에 민감해 보이는 게 있어서 여기엔 안 올렸어요`,
  skipped: (s: string) => noDot(s),
};
