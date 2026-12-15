/**
 * The shared review website (one claude.ai artifact, republished after every review; the owner shares it once).
 * Server-rendered, self-contained HTML: no data is loaded at view time and every text that came from a PR or a
 * model is escaped, so nothing in a PR can become markup or script on the page.
 */
import { packText } from "./packs.ts";
import { tokens } from "./persona.ts";
import type { ReviewFinding, ReviewJob, ReviewResult } from "./review.ts";

export interface SiteEntry {
  repo: string;
  number: number;
  status: ReviewJob["status"];
  githubUrl?: string;
  result: ReviewResult;
}

const esc = (s: unknown) =>
  String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]!);

/** ASCII-only anchor usable as #name in the artifact URL. */
export function siteAnchor(repo: string, number: number): string {
  const name = (repo.split("/")[1] ?? repo).toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-|-$/g, "");
  return `${name}-${number}`;
}

const SEV = { blocking: "머지 전 필수", major: "고쳐야 함", minor: "작은 문제" } as const;
const SEV_ORDER = ["blocking", "major", "minor"] as const;

function count(r: ReviewResult) {
  const c = { blocking: 0, major: 0, minor: 0 };
  for (const f of r.findings) c[f.severity]++;
  const raised = r.dropped.filter((d) => d.alreadyRaised).length;
  return { ...c, raised, dropped: r.dropped.length - raised, total: r.findings.length };
}

function verdict(r: ReviewResult): { text: string; kind: "bad" | "warn" | "ok" | "hold" } {
  const c = count(r);
  if (c.total) return { text: `이슈 ${c.total}개`, kind: c.blocking ? "bad" : "warn" };
  if (c.raised) return { text: `열린 지적 ${c.raised}개`, kind: "warn" };
  if (r.approveBlockers.length) return { text: "이슈 없음 · 승인 보류", kind: "hold" };
  return { text: "이슈 없음", kind: "ok" };
}

function github(e: SiteEntry): string {
  const link = (t: string) => (e.githubUrl ? `<a href="${esc(e.githubUrl)}">${t}</a>` : t);
  switch (e.status) {
    case "posted":
      return link(e.result.findings.length ? "GitHub에 코멘트함" : "GitHub에서 승인함");
    case "awaiting_approval":
      return `GitHub 게시 대기 (${esc(tokens().name)} 확인 전)`;
    case "expired":
      return "GitHub 게시 안 함 (확인 만료)";
    default:
      return "GitHub 게시 안 함";
  }
}

const date = (ms: number) => {
  const d = new Date(ms);
  const z = (n: number) => String(n).padStart(2, "0");
  return `${d.getFullYear()}-${z(d.getMonth() + 1)}-${z(d.getDate())}`;
};

/** Failure path as a chain of steps; the last one is the bad outcome. */
function flow(f: ReviewFinding): string {
  const steps = (f.flowKo ?? []).map((s) => s.trim()).filter(Boolean).slice(0, 6);
  if (steps.length < 2) return "";
  const items = steps
    .map((s, i) => `<li class="st${i === steps.length - 1 ? " bad" : ""}"><b>${i + 1}</b>${esc(s)}</li>`)
    .join('<li class="ar" aria-hidden="true"></li>');
  return `<figure class="flow"><ol aria-label="${esc(`실패 흐름: ${steps.join(" → ")}`)}">${items}</ol><figcaption>어떻게 문제가 되는지, 순서대로</figcaption></figure>`;
}

function findingCard(e: SiteEntry, f: ReviewFinding): string {
  const href = `https://github.com/${e.repo}/blob/${e.result.pr.headSha}/${f.path}${f.line ? `#L${f.line}` : ""}`;
  return `<article class="card ${f.severity}">
<header><span class="sev">${SEV[f.severity]}</span><h4>${esc(f.titleKo)}</h4></header>
<a class="loc" href="${esc(href)}">${esc(f.path)}${f.line ? `:${f.line}` : ""}</a>
${flow(f)}
<p>${esc(f.whyKo)}</p>
${f.fixKo ? `<p class="fix"><span>고치는 방법</span>${esc(f.fixKo)}</p>` : ""}
</article>`;
}

function tally(r: ReviewResult): string {
  const c = count(r);
  const all = c.total + c.raised + c.dropped || 1;
  const seg = (n: number, cls: string, label: string) =>
    n ? `<span class="seg ${cls}" style="flex:${n}" title="${esc(label)} ${n}개"></span>` : "";
  return `<div class="tally" role="img" aria-label="${esc(`검토한 지적 ${all}개 중 남긴 이슈 ${c.total}개, 이미 달린 지적 ${c.raised}개, 걸러낸 지적 ${c.dropped}개`)}">
<div class="bar">${seg(c.total, "kept", "남긴 이슈")}${seg(c.raised, "raised", "이미 달린 지적")}${seg(c.dropped, "gone", "걸러낸 지적")}</div>
<p class="legend"><span><i class="kept"></i>남긴 이슈 ${c.total}</span>${c.raised ? `<span><i class="raised"></i>이미 달린 지적 ${c.raised}</span>` : ""}<span><i class="gone"></i>걸러낸 지적 ${c.dropped}</span></p>
</div>`;
}

function section(e: SiteEntry): string {
  const r = e.result;
  const v = verdict(r);
  const repoName = e.repo.split("/")[1] ?? e.repo;
  const blockers = !r.findings.length && r.approveBlockers.length ? `<p class="note">승인하지 않은 이유: ${esc(r.approveBlockers.join(", "))}</p>` : "";
  const fixed = r.resolved?.length
    ? `<div class="fixed"><h4>지난 리뷰에서 고쳐진 것 ${r.resolved.length}개</h4><ul>${r.resolved
        .map((x) => `<li><b>${esc(x.titleKo)}</b> ${esc(x.howKo)}</li>`)
        .join("")}</ul></div>`
    : "";
  const dropped = r.dropped.length
    ? `<details><summary>걸러낸 지적 ${r.dropped.length}개와 이유</summary><ul>${r.dropped
        .map((d) => `<li>${d.alreadyRaised ? '<span class="tag">이미 지적됨</span>' : ""}<b>${esc(d.titleKo)}</b> ${esc(d.reasonKo)}</li>`)
        .join("")}</ul></details>`
    : "";
  return `<section class="band review" id="${siteAnchor(e.repo, e.number)}">
<div class="wrap">
<h2>${esc(repoName)} #${e.number} <span class="v ${v.kind}">${esc(v.text)}</span></h2>
<p class="meta">${esc(r.pr.title)}<br>${date(r.reviewedAt)} · 작성자 ${esc(r.pr.author)} · +${r.pr.additions}/−${r.pr.deletions} · 커밋 ${esc(r.pr.headSha.slice(0, 7))} · <a href="${esc(r.pr.url)}">PR 보기</a> · ${github(e)}</p>
<p class="lead">${esc(r.summaryKo)}</p>
${blockers}
${fixed}
${tally(r)}
${r.findings.length ? `<div class="cards">${r.findings.map((f) => findingCard(e, f)).join("\n")}</div>` : ""}
${dropped}
</div>
</section>`;
}

function boardRow(e: SiteEntry, max: number): string {
  const c = count(e.result);
  const v = verdict(e.result);
  const w = (n: number) => `${Math.max(0, (n / max) * 100).toFixed(1)}%`;
  const segs = SEV_ORDER.map((s) => (c[s] ? `<span class="seg ${s}" style="width:${w(c[s])}" title="${SEV[s]} ${c[s]}개"></span>` : "")).join("");
  const label = `${e.repo.split("/")[1] ?? e.repo} #${e.number}`;
  return `<li><a href="#${siteAnchor(e.repo, e.number)}"><span class="name">${esc(label)}</span><span class="track">${segs || '<span class="clean">이슈 없음</span>'}</span><span class="v ${v.kind}">${esc(v.text)}</span></a></li>`;
}

export function renderSite(entries: SiteEntry[], updatedAt = Date.now()): string {
  const list = [...entries].sort((a, b) => b.result.reviewedAt - a.result.reviewedAt);
  const open = list.reduce((n, e) => n + e.result.findings.length, 0);
  const blocking = list.reduce((n, e) => n + count(e.result).blocking, 0);
  const max = Math.max(1, ...list.map((e) => e.result.findings.length));
  const headline = list.length
    ? `리뷰 ${list.length}건 · 남은 이슈 ${open}개${blocking ? ` (머지 전 필수 ${blocking}개)` : ""}`
    : "아직 리뷰가 없어요";
  return `<!DOCTYPE html>
<html lang="ko">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>${esc(packText("siteTitle", "PR 리뷰"))}</title>
<meta name="claude:search" content="${esc(packText("siteSearch", "저장소의 풀 리퀘스트 자동 리뷰 결과를 모은 페이지. 맨 위 점검판에서 PR별 판정과 심각도 막대를 보고, PR마다 실제로 문제가 되는 이슈를 실패 흐름 도해, 문제인 이유, 고치는 방법과 함께 읽는다. 걸러낸 지적과 그 이유도 접어서 담은 코드 리뷰 보고서."))}">
<link rel="preconnect" href="https://fonts.googleapis.com">
<link href="https://fonts.googleapis.com/css2?family=Inter+Tight:wght@600;700&family=Inter:wght@400;600&display=swap" rel="stylesheet">
<style>
/* VOICE work: a review write-up read by the team, findings first
   IDEA an inspection board: every PR gets a row with its verdict, every issue a failure path
   PICTURE the board of PRs with severity bars, then one step-by-step failure chain per issue
   COLOUR deep green ground up top, white below; coral for trouble, lime-white for clear
   TYPE Inter Tight 700 + Inter
   LAYOUT board across the first screen; sections stack; flows run sideways, downward on phones */
:root{color-scheme:light dark;--bg:light-dark(#ffffff,#0c1714);--ink:light-dark(#10231f,#e8f0ed);--mute:light-dark(#55665f,#9fb3ab);--line:light-dark(#d5e0dc,#27413a);--card:light-dark(#f6faf8,#12221e);--green:#00463c;--lime:#e6f5c8;--coral:#ff6f59;--major:light-dark(#f08a47,#f5a56f);--minor:light-dark(#9aa9a3,#6f857d)}
:root[data-theme=light]{color-scheme:light}
:root[data-theme=dark]{color-scheme:dark}
*{box-sizing:border-box;min-width:0}
html{scroll-padding-top:16px}
body{margin:0;background:var(--bg);color:var(--ink);font:16px/1.6 Inter,system-ui,-apple-system,"Apple SD Gothic Neo","Malgun Gothic",sans-serif;overflow-x:clip}
a{color:inherit;text-underline-offset:3px}
.band{padding-block:clamp(28px,4vw,56px);padding-left:max(5vw,16px,env(safe-area-inset-left,0px));padding-right:max(5vw,16px,env(safe-area-inset-right,0px))}
.wrap{max-width:1040px;margin:0 auto}
h1,h2,h4{font-family:"Inter Tight",Inter,sans-serif;letter-spacing:-.02em;line-height:1.1;margin:0;text-wrap:balance}
.top{background:var(--green);color:#fff}
.top h1{font-size:clamp(32px,5vw,48px)}
.top .sum{font-size:18px;margin:10px 0 24px;color:var(--lime)}
.board{list-style:none;margin:0;padding:0;display:grid;gap:8px}
.board a{display:grid;grid-template-columns:minmax(0,11em) minmax(0,1fr) auto;align-items:center;gap:14px;padding:10px 12px;border-radius:10px;background:rgba(255,255,255,.06);text-decoration:none}
.board a:hover,.board a:focus-visible{background:rgba(255,255,255,.14);outline:none}
.name{font-weight:600;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.track{display:flex;height:16px;gap:3px;align-items:center}
.track .seg{height:100%;border-radius:4px}
.seg.blocking{background:var(--coral)}
.seg.major{background:#f5a56f}
.seg.minor{background:#b9c9c2}
.clean{font-size:13px;color:var(--lime)}
.v{display:inline-block;font-size:13px;font-weight:600;padding:3px 10px;border-radius:999px;white-space:nowrap;vertical-align:middle}
.v.bad{background:var(--coral);color:#2b0a04}
.v.warn{background:#f5a56f;color:#2b1404}
.v.ok{background:var(--lime);color:#123b17}
.v.hold{background:#d9e2de;color:#1d2b26}
.key{display:flex;flex-wrap:wrap;gap:6px 18px;margin:14px 0 0;font-size:13px;color:#cfe3dc}
.key i{display:inline-block;width:10px;height:10px;border-radius:3px;margin-right:6px;vertical-align:-1px}
.review+.review{border-top:1px solid var(--line)}
.review h2{font-size:clamp(26px,3.6vw,36px)}
.review h2 .v{margin-left:6px;font-family:Inter,sans-serif;letter-spacing:0}
.meta{color:var(--mute);font-size:14px;margin:10px 0 0}
.lead{font-size:17px;max-width:70ch;margin:16px 0}
.note{margin:0 0 14px;font-size:15px;color:var(--mute)}
.tally{margin:8px 0 24px;max-width:640px}
.tally .bar{display:flex;height:12px;border-radius:6px;overflow:hidden;background:var(--line)}
.seg.kept{background:var(--coral)}
.seg.raised{background:#f5a56f}
.seg.gone{background:var(--minor)}
.legend{display:flex;flex-wrap:wrap;gap:4px 16px;font-size:13px;color:var(--mute);margin:8px 0 0}
.legend i{display:inline-block;width:10px;height:10px;border-radius:3px;margin-right:6px;vertical-align:-1px}
i.kept{background:var(--coral)}
i.raised{background:#f5a56f}
i.gone{background:var(--minor)}
.cards{display:grid;gap:16px}
.card{background:var(--card);border:1px solid var(--line);border-radius:14px;padding:18px clamp(14px,2.4vw,24px)}
.card header{display:flex;flex-wrap:wrap;gap:8px 12px;align-items:baseline}
.card h4{font-size:20px;flex:1 1 20em}
.sev{font-size:13px;font-weight:600;padding:2px 10px;border-radius:999px;white-space:nowrap}
.blocking .sev{background:var(--coral);color:#2b0a04}
.major .sev{background:#f5a56f;color:#2b1404}
.minor .sev{background:var(--line);color:var(--ink)}
.loc{display:inline-block;margin-top:6px;font-size:14px;color:var(--mute);overflow-wrap:anywhere}
.flow{margin:16px 0 12px;overflow-x:auto}
.flow ol{list-style:none;margin:0;padding:2px;display:grid;grid-auto-flow:column;grid-auto-columns:minmax(118px,1fr) 22px;align-items:stretch}
.flow .st{border:1.5px solid var(--ink);border-radius:10px;padding:10px 12px;font-size:14px;line-height:1.4;background:var(--bg)}
.flow .st b{display:block;font-size:12px;color:var(--mute);margin-bottom:2px}
.flow .st.bad{border-color:var(--coral);background:color-mix(in srgb,var(--coral) 16%,var(--bg))}
.flow .ar{display:flex;align-items:center;justify-content:center}
.flow .ar::before{content:"";width:14px;height:2px;background:var(--ink);box-shadow:none}
.flow .ar::after{content:"";border:5px solid transparent;border-left:7px solid var(--ink);margin-left:-1px}
.flow figcaption{font-size:13px;color:var(--mute);margin-top:6px}
.fix{border-left:3px solid var(--green);padding-left:12px}
:root[data-theme=dark] .fix{border-left-color:var(--lime)}
.fix span{display:block;font-size:13px;font-weight:600;color:var(--mute)}
details{margin-top:18px;border:1px solid var(--line);border-radius:12px;padding:12px 16px}
summary{cursor:pointer;font-weight:600}
details ul{margin:10px 0 0;padding-left:18px}
details li{margin:6px 0;color:var(--mute)}
details li b{color:var(--ink);margin-right:6px}
.tag{font-size:12px;font-weight:600;background:#f5a56f;color:#2b1404;border-radius:6px;padding:1px 6px;margin-right:6px}
.fixed{margin:0 0 18px;padding:12px 16px;border-radius:12px;background:color-mix(in srgb,var(--lime) 55%,var(--bg))}
.fixed h4{font-size:15px;margin:0 0 6px;color:var(--ink)}
.fixed ul{margin:0;padding-left:18px}
.fixed li{margin:4px 0;font-size:15px}
.fixed li b{margin-right:6px}
footer{color:var(--mute);font-size:13px;border-top:1px solid var(--line)}
@media(max-width:600px){.board a{grid-template-columns:minmax(0,1fr) auto;row-gap:6px}.board .track{grid-column:1/-1;grid-row:2}.flow ol{grid-auto-flow:row;grid-auto-columns:auto;grid-auto-rows:auto}.flow .ar{height:22px}.flow .ar::before{width:2px;height:12px}.flow .ar{flex-direction:column}.flow .ar::after{border:5px solid transparent;border-top:7px solid var(--ink);margin:-1px 0 0}}
</style>
</head>
<body>
<header class="band top">
<div class="wrap">
<h1>${esc(packText("siteTitle", "PR 리뷰"))}</h1>
<p class="sum">${esc(headline)}</p>
${list.length ? `<ol class="board">${list.map((e) => boardRow(e, max)).join("")}</ol>
<p class="key"><span><i style="background:var(--coral)"></i>머지 전 필수</span><span><i style="background:#f5a56f"></i>고쳐야 함</span><span><i style="background:#b9c9c2"></i>작은 문제</span><span>막대 길이 = 이슈 수</span></p>` : ""}
</div>
</header>
<main>
${list.map(section).join("\n")}
</main>
<footer class="band"><div class="wrap">PR 요청을 받으면 자동으로 리뷰해서 실제로 문제가 될 지적만 남겨요. GitHub 리뷰는 ${esc(tokens().nameI)} 확인한 뒤에만 올라가요. 마지막 갱신 ${date(updatedAt)}</div></footer>
<script>{const go=()=>{const id=decodeURIComponent(location.hash.slice(1));const el=id&&document.getElementById(id);if(el)el.scrollIntoView({block:"start"})};addEventListener("hashchange",go);go();}</script>
</body>
</html>
`;
}
