/**
 * knowledge/reviews.md: what the bot's PR reviews found, per PR and per reviewed commit, newest first. The
 * answering model reads it for follow-ups in the thread ("리뷰 어떻게 됐어?", "머지해도 돼?"), so it answers from
 * the actual results instead of guessing. Merge decisions stay the owner's.
 */
import { tokens } from "./persona.ts";
import fs from "node:fs";
import path from "node:path";
import { privateTerms } from "./answer.ts";
import { KNOWLEDGE_DIR } from "./config.ts";
import { egressProblem } from "./review-guard.ts";
import { knownSecrets, type ReviewJob, reviewStore } from "./review.ts";

export const REVIEWS_MD = path.join(KNOWLEDGE_DIR, "reviews.md");

const when = (ms: number) => {
  const d = new Date(ms);
  const z = (n: number) => String(n).padStart(2, "0");
  return `${d.getFullYear()}-${z(d.getMonth() + 1)}-${z(d.getDate())} ${z(d.getHours())}:${z(d.getMinutes())}`;
};

function githubState(j: ReviewJob): string {
  switch (j.status) {
    case "posted":
      return `GitHub에 올림 (${j.githubUrl ?? ""})`;
    case "awaiting_approval":
      return `GitHub 게시는 ${tokens().name} 확인(✅) 대기`;
    case "rejected":
      return `${tokens().nameI} GitHub 게시를 거절(❌)`;
    case "expired":
      return "확인 만료로 GitHub에 안 올림";
    default:
      return `GitHub에 안 올림${j.note ? ` (${j.note.replace(/^승인하지 않아요: /, "")})` : ""}`;
  }
}

export function renderReviewKnowledge(jobs: ReviewJob[]): string {
  const byPr = new Map<string, ReviewJob[]>();
  for (const j of jobs) {
    if (!j.result) continue;
    const k = `${j.repo}#${j.number}`;
    (byPr.get(k) ?? byPr.set(k, []).get(k)!).push(j);
  }
  const prs = [...byPr.entries()]
    .map(([k, js]) => [k, js.sort((a, b) => b.result!.reviewedAt - a.result!.reviewedAt)] as const)
    .sort((a, b) => b[1][0].result!.reviewedAt - a[1][0].result!.reviewedAt)
    .slice(0, 20);
  const lines = [
    "# PR 리뷰 기록 (봇이 자동으로 남김)",
    `PR마다 최근 리뷰가 위에 있다. 커밋이 바뀌면 다시 리뷰한다. 머지 여부는 ${tokens().nameI} 정한다.`,
    "",
  ];
  for (const [k, js] of prs) {
    const latest = js[0].result!;
    lines.push(`## ${k.replace(/^[^/]+\//, "")} — ${latest.pr.title}`, `PR: ${latest.pr.url} · 작성자 ${latest.pr.author}`);
    const seen = new Set<string>();
    for (const j of js) {
      const r = j.result!;
      const key = `${r.pr.headSha}:${r.reviewedAt}`;
      if (seen.has(key) || seen.size >= 5) continue;
      seen.add(key);
      const blockers = !r.findings.length && r.approveBlockers.length ? ` · 승인 안 함: ${r.approveBlockers.join(", ")}` : "";
      lines.push(`- ${when(r.reviewedAt)} · 커밋 ${r.pr.headSha.slice(0, 7)} · 이슈 ${r.findings.length}개${blockers} · ${githubState(j)}`);
      for (const f of r.findings) lines.push(`  - [${f.severity}] ${f.titleKo} (${f.path}${f.line ? `:${f.line}` : ""})`);
      for (const x of r.resolved ?? []) lines.push(`  - [고쳐짐] ${x.titleKo} — ${x.howKo}`);
    }
    lines.push("");
  }
  return lines.join("\n");
}

export function writeReviewKnowledge(): void {
  try {
    const md = renderReviewKnowledge(reviewStore.read().jobs);
    if (egressProblem(md, knownSecrets(), privateTerms())) return; // never write a suspicious string into knowledge
    fs.mkdirSync(KNOWLEDGE_DIR, { recursive: true });
    fs.writeFileSync(REVIEWS_MD, md);
  } catch {
    /* knowledge is best effort */
  }
}
