/**
 * Local review tours: one self-contained HTML page per review (pr-tour style: steps on the left, the focused code on the
 * right), viewable only on this Mac inside the SlackMe app. The repos may be private, so nothing here is ever published:
 * the page loads nothing from the network (CSP default-src 'none'; highlight.js is inlined from vendor/pr-tour),
 * GitHub appears only as plain links, and every PR / model / code string is HTML-escaped on the server side.
 *
 *   step 0  overview — verdict, the review's summary, files touched
 *   1..n    findings, blocking → major → minor, then path:line — the note on that line, why + fix + flow folded into
 *           2–3 short lines; a line outside the diff shows ±15 lines from head, marked "변경 밖"
 *   (none)  zero findings → the changed code and "이슈 없음"
 *   last    dropped points, collapsed
 * Written to state/review-tours/<repo>-<n>-<sha7>.html (dir 0700, file 0600).
 */
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { REVIEW_DIR, ROOT, STATE_DIR } from "./config.ts";
import type { ReviewFinding, ReviewJob, ReviewResult } from "./review.ts";

export type RowKind = "hunk" | "ctx" | "add" | "del";
export interface Row {
  kind: RowKind;
  old?: number;
  new?: number;
  text: string;
  hit?: boolean;
}
export interface TourStep {
  kind: "overview" | "finding" | "changes" | "dropped";
  title: string;
  severity?: ReviewFinding["severity"];
  path?: string;
  line?: number;
  outside?: boolean; // the cited line is not in the diff
  text: string[];
  rows: Row[];
  files?: { path: string; add: number; del: number }[];
  dropped?: { title: string; reason: string; raised: boolean }[];
  /** finding steps: the flow from trigger to bad outcome (flowKo). */
  flow?: string[];
  /** overview: one diagram per finding, each linking to its step. */
  diagrams?: { step: number; title: string; severity: ReviewFinding["severity"]; flow: string[]; where: string }[];
  /** overview: the functions/methods each file changes; the ones holding a finding link to it. */
  methods?: { path: string; add: number; del: number; items: { name: string; step?: number; severity?: ReviewFinding["severity"]; removed?: boolean }[]; more: number }[];
  methodsMore?: number;
  /** overview of a big PR: changes by folder. */
  dirs?: { dir: string; files: number; add: number; del: number; gone: boolean }[];
  /** changed test files (counted, not itemised). */
  tests?: number;
}
export interface Tour {
  repo: string;
  number: number;
  title: string;
  url: string;
  head: string;
  base: string;
  reviewedAt: number;
  verdict: string;
  steps: TourStep[];
}

export type Git = (args: string[]) => string;
export const SEVERITY_RANK: Record<ReviewFinding["severity"], number> = { blocking: 0, major: 1, minor: 2 };
const SEVERITY_WORD: Record<ReviewFinding["severity"], string> = { blocking: "중요", major: "보통", minor: "사소" };
const MAX_ROWS = 160;
const CONTEXT = 15;

/** A unified diff (one file) → rows. */
export function parseDiff(diff: string): Row[] {
  const rows: Row[] = [];
  let o = 0;
  let n = 0;
  let inHunk = false;
  for (const line of diff.split("\n")) {
    const h = line.match(/^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@(.*)$/);
    if (h) {
      o = Number(h[1]);
      n = Number(h[2]);
      inHunk = true;
      rows.push({ kind: "hunk", text: line });
      continue;
    }
    if (!inHunk || line.startsWith("\\")) continue;
    if (line.startsWith("+")) rows.push({ kind: "add", new: n++, text: line.slice(1) });
    else if (line.startsWith("-")) rows.push({ kind: "del", old: o++, text: line.slice(1) });
    else if (line.startsWith(" ")) rows.push({ kind: "ctx", old: o++, new: n++, text: line.slice(1) });
  }
  return rows;
}

/** The hunk that contains new-side line `line`, trimmed around it; null when the line is outside the diff. */
export function hunkAround(rows: Row[], line: number): Row[] | null {
  let start = -1;
  for (let i = 0; i < rows.length; i++) {
    if (rows[i].kind === "hunk") start = i;
    if (rows[i].new === line && rows[i].kind !== "del") {
      let end = rows.findIndex((r, j) => j > i && r.kind === "hunk");
      if (end < 0) end = rows.length;
      const hunk = rows.slice(start, end).map((r) => (r.new === line && r.kind !== "del" ? { ...r, hit: true } : r));
      const at = hunk.findIndex((r) => r.hit);
      return hunk.slice(Math.max(0, at - 20), at + 21);
    }
  }
  return null;
}

function trimRows(rows: Row[], max = MAX_ROWS): Row[] {
  return rows.length > max ? [...rows.slice(0, max), { kind: "hunk", text: `… ${rows.length - max}줄 더 있어요` }] : rows;
}

// Declarations, by line: JS/TS, Rust, Go, Python, Solidity, plus classes / impls. Names only (escaped when rendered).
const DECL: RegExp[] = [
  /^\s*(?:export\s+)?(?:default\s+)?(?:async\s+)?function\s*\*?\s*([A-Za-z_$][\w$]*)/,
  /^\s*(?:export\s+)?(?:const|let)\s+([A-Za-z_$][\w$]*)\s*=\s*(?:async\s*)?(?:\([^)]*\)|[A-Za-z_$][\w$]*)\s*(?::[^=]+)?=>/,
  /^\s*(?:pub(?:\([^)]*\))?\s+)?(?:async\s+)?(?:const\s+)?(?:unsafe\s+)?fn\s+([A-Za-z_]\w*)/,
  /^\s*func\s+(?:\([^)]*\)\s*)?([A-Za-z_]\w*)/,
  /^\s*(?:async\s+)?def\s+([A-Za-z_]\w*)/,
  /^\s*(?:(?:public|private|protected|static|readonly|override|abstract|async|get|set)\s+)*(#?[A-Za-z_$][\w$]*)\s*(?:<[^>()]*>)?\s*\([^()]*\)\s*(?::\s*[^=;{()]+)?\s*\{\s*$/,
  /^\s*(?:(?:public|private|protected|static|readonly|override|abstract|async|get|set)\s+)+(#?[A-Za-z_$][\w$]*)\s*(?:<[^>()]*>)?\s*\(\s*$/,
  /^\s*(#[A-Za-z_$][\w$]*)\s*(?:<[^>()]*>)?\s*\(/,
  /^\s*(?:export\s+)?(?:default\s+)?(?:abstract\s+)?class\s+([A-Za-z_$][\w$]*)/,
  /^\s*(?:pub(?:\([^)]*\))?\s+)?(?:struct|enum|trait)\s+([A-Za-z_]\w*)/,
  /^\s*impl(?:<[^>]*>)?\s+(?:[A-Za-z_][\w:]*\s+for\s+)?([A-Za-z_][\w:]*)/,
];
const NOT_NAMES = new Set([
  "if", "for", "while", "switch", "catch", "return", "else", "do", "try", "with", "function", "await", "new", "super", "this",
  "it", "test", "describe", "expect", "assert", "beforeEach", "afterEach", "beforeAll", "afterAll", "console", "require", "typeof",
]);
/** A class, struct, enum, trait, interface or impl line: where an enclosing-method search stops. */
const TYPE_DECL = /^\s*(?:export\s+)?(?:default\s+)?(?:pub(?:\([^)]*\))?\s+)?(?:abstract\s+)?(?:class|struct|enum|trait|interface|impl)\b/;
/** Test files: counted, not itemised (their "methods" are mostly test names). */
export const isTestPath = (p: string) => /(^|\/)(tests?|__tests__)\/|[._-](test|spec)\.[A-Za-z]+$/.test(p);
export function declName(line: string): string | undefined {
  for (const re of DECL) {
    const m = re.exec(line);
    if (m?.[1] && !NOT_NAMES.has(m[1])) return m[1].trim().slice(0, 60);
  }
  return undefined;
}

/** Per file, the declarations a diff touches: hunk-header context (the enclosing function or class), new ones, and
 *  removed ones (a name only removed is marked so). */
export function changedMethods(diff: string): Map<string, { name: string; removed?: boolean }[]> {
  const seen = new Map<string, { names: string[]; added: Set<string>; removed: Set<string> }>();
  let file = "";
  const at = () => seen.get(file) ?? seen.set(file, { names: [], added: new Set(), removed: new Set() }).get(file)!;
  const note = (n: string | undefined, kind?: "added" | "removed") => {
    if (!file || !n) return;
    const e = at();
    if (!e.names.includes(n)) e.names.push(n);
    if (kind) e[kind].add(n);
  };
  for (const line of diff.split("\n")) {
    if (line.startsWith("diff --git ")) {
      file = / b\/(.+)$/.exec(line)?.[1] ?? "";
      continue;
    }
    if (line.startsWith("+++ ") || line.startsWith("--- ")) continue;
    const h = /^@@ [^@]+ @@ ?(.*)$/.exec(line);
    if (h) note(declName(h[1]));
    else if (line.startsWith("+")) note(declName(line.slice(1)), "added");
    else if (line.startsWith("-")) note(declName(line.slice(1)), "removed");
  }
  const out = new Map<string, { name: string; removed?: boolean }[]>();
  for (const [f, e] of seen) out.set(f, e.names.map((name) => (e.removed.has(name) && !e.added.has(name) ? { name, removed: true } : { name })));
  return out;
}

/** The declaration enclosing a line (searching upwards, at most 400 lines). */
export function enclosing(lines: string[], line: number): string | undefined {
  let best: string | undefined;
  let indent = Infinity;
  for (let i = Math.min(line, lines.length) - 1; i >= 0 && i >= line - 600; i--) {
    const l = lines[i];
    const n = declName(l);
    if (!n) continue;
    const ind = l.length - l.trimStart().length;
    if (ind >= indent) continue; // a sibling or something nested above: not enclosing
    if (TYPE_DECL.test(l)) break; // reached the class / impl: the method found so far is the answer
    best = n;
    indent = ind;
    if (ind === 0) break;
  }
  return best;
}

/** Build the tour from a review result and the local clone (through `git`), base = the PR's base commit. */
export function buildTour(job: Pick<ReviewJob, "repo" | "number">, r: ReviewResult, base: string, git: Git): Tour {
  const head = r.pr.headSha;
  const mb = git(["merge-base", base, head]).trim();
  const fileDiff = (p: string) => parseDiff(git(["diff", "--no-color", "--no-ext-diff", "-U3", mb, head, "--", p]));
  const files = git(["diff", "--numstat", mb, head])
    .split("\n")
    .filter(Boolean)
    .map((l) => {
      const [a, d, ...p] = l.split("\t");
      return { path: p.join("\t"), add: Number(a) || 0, del: Number(d) || 0 };
    });
  const verdict = r.approveBlockers.length
    ? `승인 안 함 (${r.approveBlockers.join(", ")})`
    : r.findings.length
      ? `고칠 점 ${r.findings.length}개`
      : "문제없어 보여요";
  const steps: TourStep[] = [
    { kind: "overview", title: "한눈에 보기", text: [verdict, r.summaryKo], rows: [], files },
  ];
  const ordered = [...r.findings].sort(
    (a, b) => SEVERITY_RANK[a.severity] - SEVERITY_RANK[b.severity] || a.path.localeCompare(b.path) || (a.line ?? 0) - (b.line ?? 0),
  );
  for (const f of ordered) {
    const text = [f.whyKo, f.fixKo ? `고치려면 ${f.fixKo}` : "", f.flowKo?.length ? f.flowKo.join(" → ") : ""].filter(Boolean);
    let rows: Row[];
    let outside = false;
    if (f.line) {
      const inDiff = hunkAround(fileDiff(f.path), f.line);
      if (inDiff) rows = inDiff;
      else {
        outside = true;
        let lines: string[] = [];
        try {
          lines = git(["show", `${head}:${f.path}`]).split("\n");
        } catch {
          /* file gone at head */
        }
        const from = Math.max(1, f.line - CONTEXT);
        rows = lines.slice(from - 1, f.line + CONTEXT).map((t, i) => ({ kind: "ctx" as const, new: from + i, text: t, ...(from + i === f.line ? { hit: true } : {}) }));
      }
    } else rows = trimRows(fileDiff(f.path));
    steps.push({ kind: "finding", title: f.titleKo, severity: f.severity, path: f.path, line: f.line, outside, text, rows, flow: f.flowKo ?? [] });
  }
  if (!ordered.length) {
    const top = [...files].sort((a, b) => b.add + b.del - (a.add + a.del)).slice(0, 3);
    steps.push({
      kind: "changes",
      title: "바뀐 코드",
      text: ["이슈 없음", files.length > top.length ? `변경 파일 ${files.length}개 중 큰 것 ${top.length}개만 보여요` : ""].filter(Boolean),
      rows: top.flatMap((f) => [{ kind: "hunk" as const, text: f.path }, ...trimRows(fileDiff(f.path), 60)]),
    });
  }
  if (r.dropped.length)
    steps.push({
      kind: "dropped",
      title: `걸러낸 지적 ${r.dropped.length}개`,
      text: [],
      rows: [],
      dropped: r.dropped.map((d) => ({ title: d.titleKo, reason: d.reasonKo, raised: !!d.alreadyRaised })),
    });
  // The first page: a diagram per finding and the methods each file changes, all linking to their steps.
  const found = steps.map((s, i) => ({ s, i })).filter(({ s }) => s.kind === "finding");
  steps[0].diagrams = found.map(({ s, i }) => ({
    step: i,
    title: s.title,
    severity: s.severity!,
    flow: s.flow ?? [],
    where: s.path ? `${s.path.split("/").pop()}${s.line ? `:${s.line}` : ""}` : "",
  }));
  const headFiles = new Map<string, string[]>();
  const headLines = (p: string): string[] => {
    if (!headFiles.has(p)) {
      let lines: string[] = [];
      try {
        lines = git(["show", `${head}:${p}`]).split("\n");
      } catch {
        /* deleted at head */
      }
      headFiles.set(p, lines);
    }
    return headFiles.get(p)!;
  };
  const marks = new Map<string, { name: string; step: number; severity: ReviewFinding["severity"] }[]>();
  for (const { s, i } of found) {
    if (!s.path || !s.line) continue;
    const name = enclosing(headLines(s.path), s.line);
    const list = marks.get(s.path) ?? [];
    if (name && !list.some((m) => m.name === name)) marks.set(s.path, [...list, { name, step: i, severity: s.severity! }]); // first = most severe
  }
  let methodMap = new Map<string, { name: string; removed?: boolean }[]>();
  try {
    methodMap = changedMethods(git(["diff", "--no-color", "--no-ext-diff", "-U0", mb, head]));
  } catch {
    /* the overview still works without it */
  }
  const withFinding = new Set(found.map(({ s }) => s.path).filter(Boolean));
  const allMethods = files
    .filter((f) => !isTestPath(f.path) && (f.add > 0 || withFinding.has(f.path))) // tests are counted; pure deletions go to 바뀐 곳
    .map((f) => {
      const marked = marks.get(f.path) ?? [];
      const items = [
        ...marked.map((m) => ({ name: m.name, step: m.step, severity: m.severity })),
        ...(methodMap.get(f.path) ?? []).filter((n) => !marked.some((m) => m.name === n.name)),
      ];
      return { path: f.path, add: f.add, del: f.del, items: items.slice(0, 8), more: Math.max(0, items.length - 8) };
    })
    .filter((m) => m.items.length)
    .sort((a, b) => Number(withFinding.has(b.path)) - Number(withFinding.has(a.path)) || b.add + b.del - (a.add + a.del));
  steps[0].methods = allMethods.slice(0, 12);
  steps[0].methodsMore = Math.max(0, allMethods.length - 12);
  steps[0].tests = files.filter((f) => isTestPath(f.path) && f.add > 0).length; // deleted with a folder: counted under 바뀐 곳
  // A big PR reads better by folder first (e.g. "examples/web-console · 파일 85개 · 삭제").
  if (files.length > 15) {
    const byDir = new Map<string, { dir: string; files: number; add: number; del: number; gone: boolean }>();
    for (const f of files) {
      const parts = f.path.split("/");
      const dir = parts.length > 2 ? parts.slice(0, 2).join("/") : parts.length === 2 ? parts[0] : ".";
      const d = byDir.get(dir) ?? { dir, files: 0, add: 0, del: 0, gone: true };
      d.files++;
      d.add += f.add;
      d.del += f.del;
      d.gone &&= f.add === 0 && f.del > 0;
      byDir.set(dir, d);
    }
    steps[0].dirs = [...byDir.values()].sort((a, b) => b.add + b.del - (a.add + a.del)).slice(0, 10);
  }
  return { repo: job.repo, number: job.number, title: r.pr.title, url: r.pr.url, head, base, reviewedAt: r.reviewedAt, verdict, steps };
}

// ---------------------------------------------------------------- HTML

export const esc = (s: unknown) =>
  String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]!);
/** Escaped text with `inline code` shown as code (the backtick content is escaped first, so it stays text). */
export const inline = (s: unknown) => esc(s).replace(/`([^`\n]{1,200})`/g, "<code>$1</code>");
const LANG: Record<string, string> = {
  rs: "rust", ts: "typescript", tsx: "typescript", js: "javascript", mjs: "javascript", go: "go", json: "json", yml: "yaml",
  yaml: "yaml", toml: "ini", md: "markdown", sh: "bash", sql: "sql", py: "python", sol: "plaintext",
};
const langOf = (p?: string) => LANG[(p ?? "").split(".").pop() ?? ""] ?? "plaintext";
/** Only GitHub, only as a link. */
const ghLink = (u: string, label: string) => (/^https:\/\/github\.com\//.test(u) ? `<a href="${esc(u)}">${esc(label)}</a>` : "");

function codeTable(rows: Row[], lang: string): string {
  const line = (r: Row) =>
    r.kind === "hunk"
      ? `<tr class="hunk"><td colspan="4">${esc(r.text)}</td></tr>`
      : `<tr class="${r.kind}${r.hit ? " hit" : ""}"><td class="ln">${r.old ?? ""}</td><td class="ln">${r.new ?? ""}</td><td class="mk">${r.kind === "add" ? "+" : r.kind === "del" ? "-" : ""}</td><td><code class="language-${lang}">${esc(r.text)}</code></td></tr>`;
  const side = (keep: RowKind) =>
    `<table class="code">${rows.filter((r) => r.kind === "hunk" || r.kind === "ctx" || r.kind === keep).map(line).join("")}</table>`;
  return `<div class="unified"><table class="code">${rows.map(line).join("")}</table></div><div class="split"><div>${side("del")}</div><div>${side("add")}</div></div>`;
}

function stepHtml(s: TourStep, i: number): string {
  const chip = s.severity ? `<span class="chip ${s.severity}">${SEVERITY_WORD[s.severity]}</span>` : "";
  const where = s.path ? `<p class="where"><code>${esc(s.path)}${s.line ? `:${s.line}` : ""}</code>${s.outside ? ` <span class="chip outside">변경 밖</span>` : ""}</p>` : "";
  const text = s.text.map((t) => `<p>${inline(t)}</p>`).join("");
  const table = (fs: NonNullable<TourStep["files"]>) =>
    `<table class="files">${fs.map((f) => `<tr><td><code>${esc(f.path)}</code></td><td class="add">+${f.add}</td><td class="del">-${f.del}</td></tr>`).join("")}</table>`;
  const diagrams = s.diagrams?.length
    ? `<h3>도해</h3><div class="diagrams">${s.diagrams
        .map(
          (d) =>
            `<button type="button" class="diagram ${d.severity}" data-goto="${d.step}"><span class="dhead"><span class="chip ${d.severity}">${SEVERITY_WORD[d.severity]}</span> ${inline(d.title)}</span>${
              d.flow.length ? `<span class="flow">${d.flow.map((x) => `<span class="box">${inline(x)}</span>`).join('<span class="arrow">→</span>')}</span>` : ""
            }${d.where ? `<span class="dwhere"><code>${esc(d.where)}</code></span>` : ""}</button>`,
        )
        .join("")}</div>`
    : "";
  const methods = s.methods?.length
    ? `<h3>바뀐 메소드</h3><div class="methods">${s.methods
        .map(
          (m) =>
            `<div class="mfile"><div class="mpath"><code>${esc(m.path)}</code> <span class="add">+${m.add}</span> <span class="del">-${m.del}</span></div><div class="mchips">${m.items
              .map((it) =>
                it.step !== undefined
                  ? `<button type="button" class="mchip hit ${it.severity}" data-goto="${it.step}" title="지적 보기">${esc(it.name)}</button>`
                  : `<span class="mchip${it.removed ? " gone" : ""}"${it.removed ? ' title="삭제됨"' : ""}>${esc(it.name)}</span>`,
              )
              .join("")}${m.more ? `<span class="muted">외 ${m.more}개</span>` : ""}</div></div>`,
        )
        .join("")}${s.methodsMore ? `<p class="muted">파일 ${s.methodsMore}개 더</p>` : ""}${s.tests ? `<p class="muted">테스트 파일 ${s.tests}개도 바뀌었어요</p>` : ""}</div>`
    : s.tests
      ? `<p class="muted">테스트 파일 ${s.tests}개도 바뀌었어요</p>`
      : "";
  const dirs = s.dirs?.length
    ? `<h3>바뀐 곳</h3><table class="dirs">${s.dirs
        .map((d) => `<tr><td><code>${esc(d.dir)}</code></td><td class="muted">파일 ${d.files}개</td><td class="add">+${d.add}</td><td class="del">-${d.del}</td><td>${d.gone ? '<span class="chip">삭제</span>' : ""}</td></tr>`)
        .join("")}</table>`
    : "";
  // The overview folds the plain file table under its diagrams and methods.
  const files = s.files?.length
    ? s.kind === "overview"
      ? `${diagrams}${dirs}${methods}<details class="allfiles"${diagrams || methods || dirs ? "" : " open"}><summary>파일 ${s.files.length}개 모두 보기</summary>${table(s.files)}</details>`
      : table(s.files)
    : "";
  const dropped = s.dropped
    ? `<details><summary>펼치기</summary><ul>${s.dropped.map((d) => `<li>${d.raised ? '<span class="chip">이미 달린 지적</span> ' : ""}${inline(d.title)} <span class="muted">${inline(d.reason)}</span></li>`).join("")}</ul></details>`
    : "";
  return `<section class="step" data-step="${i}" id="step-${i}"><h2>${chip}${inline(s.title)}</h2>${where}<div class="note">${text}</div>${files}${dropped}${s.rows.length ? codeTable(s.rows, langOf(s.path)) : ""}</section>`;
}

const CSS = `
:root{--bg:#fbfbfb;--fg:#09090b;--muted:#64636e;--border:#e4e4e7;--panel:#fff;--add:#e6f4ea;--del:#fdecec;--hit:#fff4c2;--accent:#2171cc}
@media (prefers-color-scheme:dark){:root{--bg:#101013;--fg:#fafafa;--muted:#9f9fa9;--border:#2a2a2d;--panel:#17171a;--add:#16301f;--del:#3a1c1c;--hit:#3d3410;--accent:#59a6ff}}
*{box-sizing:border-box}html{height:100%}body{margin:0;height:100%;display:flex;flex-direction:column;overflow:hidden;font:14px/1.5 -apple-system,system-ui,sans-serif;background:var(--bg);color:var(--fg)}
header{flex:none;padding:14px 20px;border-bottom:1px solid var(--border);display:flex;gap:12px;align-items:baseline;flex-wrap:wrap}
header h1{font-size:16px;margin:0}header .meta,.muted{color:var(--muted);font-size:12px}
a{color:var(--accent)}.tour{flex:1;min-height:0;display:grid;grid-template-columns:260px 1fr}
nav{border-right:1px solid var(--border);padding:12px 8px;overflow:auto;overscroll-behavior:contain}nav button{display:flex;gap:8px;width:100%;text-align:left;background:none;border:0;color:var(--fg);padding:7px 10px;border-radius:6px;font:inherit;cursor:pointer}
nav button:hover{background:var(--border)}nav button.on{background:var(--border);font-weight:600}nav .n{color:var(--muted);min-width:1.5em}
main{padding:0 22px 24px;min-width:0;overflow:auto;overscroll-behavior:contain}.step h2{font-size:16px;margin:0 0 6px;display:flex;gap:8px;align-items:center}.note p{margin:4px 0}
.chip{font-size:11px;padding:1px 7px;border-radius:9px;border:1px solid var(--border);color:var(--muted);font-weight:500}
.chip.blocking{color:#e7000b;border-color:#e7000b}.chip.major{color:#b98a00;border-color:#b98a00}
h3{font-size:13px;font-weight:600;margin:22px 0 8px}
.diagrams{display:grid;grid-template-columns:repeat(auto-fill,minmax(300px,1fr));gap:10px}
.diagram{display:flex;flex-direction:column;gap:8px;text-align:left;font:inherit;color:var(--fg);background:var(--panel);border:1px solid var(--border);border-left-width:3px;border-radius:8px;padding:12px;cursor:pointer}
.diagram:hover{border-color:var(--accent)}.diagram.blocking{border-left-color:#e7000b}.diagram.major{border-left-color:#b98a00}
.dhead{font-weight:600;font-size:13px;line-height:1.45}.flow{display:flex;flex-wrap:wrap;align-items:center;gap:4px}
.box{font-size:12px;line-height:1.4;background:var(--bg);border:1px solid var(--border);border-radius:6px;padding:3px 8px}.arrow{color:var(--muted);font-size:12px}
.dwhere code{font-size:11px;color:var(--muted)}
.methods{display:flex;flex-direction:column;gap:12px}.mpath code{font-size:12px;color:var(--muted)}.mpath .add{color:#1c882d;font-size:12px}.mpath .del{color:#e7000b;font-size:12px}
.mchips{display:flex;flex-wrap:wrap;gap:6px;margin-top:5px}
.mchip{font:12px ui-monospace,SFMono-Regular,Menlo,monospace;border:1px solid var(--border);border-radius:6px;padding:2px 8px;background:var(--panel);color:var(--fg)}
button.mchip{cursor:pointer}.mchip.hit{font-weight:600}.mchip.hit.blocking{border-color:#e7000b;color:#e7000b}.mchip.hit.major{border-color:#b98a00;color:#8a6700}.mchip.hit:hover{background:var(--hit)}
.mchip.gone{text-decoration:line-through;color:var(--muted)}
table.dirs td{padding:3px 12px 3px 0;font-size:12px}table.dirs td.add{color:#1c882d}table.dirs td.del{color:#e7000b}
details.allfiles{margin-top:20px}details.allfiles summary{cursor:pointer;color:var(--muted);font-size:12px}
.where code{font-size:12px;color:var(--muted)}.note code,h2 code,nav code,li code{font:0.92em ui-monospace,SFMono-Regular,Menlo,monospace;background:var(--border);padding:1px 4px;border-radius:4px}table.code{border-collapse:collapse;width:100%;font:12px/1.55 ui-monospace,SFMono-Regular,Menlo,monospace;background:var(--panel);border:1px solid var(--border);border-radius:8px;margin-top:10px}
table.code td{padding:0 8px;vertical-align:top;white-space:pre}table.code td.ln{color:var(--muted);text-align:right;user-select:none;width:1%}
td.mk{width:1%;color:var(--muted)}tr.add{background:var(--add)}tr.del{background:var(--del)}tr.hit{background:var(--hit);outline:1px solid var(--accent)}
tr.hunk td{color:var(--muted);padding:4px 8px;border-top:1px solid var(--border)}
table.files td{padding:2px 10px 2px 0;font-size:12px}td.add{color:#1c882d}td.del{color:#e7000b}
.split{display:none;grid-template-columns:1fr 1fr;gap:8px}.split-on .split{display:grid}.split-on .unified{display:none}
.tools{display:flex;gap:8px;align-items:center;position:sticky;top:0;z-index:1;background:var(--bg);padding:12px 0 10px;margin:0}.tools button{font:inherit;font-size:12px;padding:3px 10px;border:1px solid var(--border);border-radius:6px;background:var(--panel);color:var(--fg);cursor:pointer}
.js .step{display:none}.js .step.on{display:block}
.hljs-keyword,.hljs-built_in{color:#7f22fe}.hljs-string{color:#1c882d}.hljs-comment{color:var(--muted)}.hljs-number,.hljs-literal{color:#b98a00}.hljs-title,.hljs-type{color:var(--accent)}
`;

const UI = `
(function(){document.body.classList.add('js');var steps=[].slice.call(document.querySelectorAll('.step'));var navs=[].slice.call(document.querySelectorAll('nav button'));var cur=0;
function show(i){cur=Math.max(0,Math.min(steps.length-1,i));steps.forEach(function(s,j){s.classList.toggle('on',j===cur)});navs.forEach(function(b,j){b.classList.toggle('on',j===cur)});document.getElementById('pos').textContent=(cur+1)+' / '+steps.length;var mainEl=document.querySelector('main');if(mainEl)mainEl.scrollTop=0;if(navs[cur]&&navs[cur].scrollIntoView)navs[cur].scrollIntoView({block:'nearest'});try{history.replaceState(null,'','#s'+cur)}catch(e){}}
navs.forEach(function(b,j){b.addEventListener('click',function(){show(j)})});
[].forEach.call(document.querySelectorAll('[data-goto]'),function(el){el.addEventListener('click',function(){show(+el.getAttribute('data-goto'))})});
document.getElementById('prev').addEventListener('click',function(){show(cur-1)});document.getElementById('next').addEventListener('click',function(){show(cur+1)});
var split=document.getElementById('split');split.addEventListener('click',function(){var on=document.body.classList.toggle('split-on');split.textContent=on?'한 줄로 보기':'나란히 보기'});
document.addEventListener('keydown',function(e){if(e.key==='ArrowRight'||e.key==='j')show(cur+1);if(e.key==='ArrowLeft'||e.key==='k')show(cur-1)});
if(window.hljs){[].forEach.call(document.querySelectorAll('code[class^="language-"]'),function(el){var l=el.className.slice(9);if(hljs.getLanguage(l)){el.innerHTML=hljs.highlight(el.textContent,{language:l,ignoreIllegals:true}).value}})}
var m=/^#s([0-9]+)$/.exec(location.hash);show(m?+m[1]:0)})();`;

const kst = (ms: number) => new Date(ms + 9 * 3600_000).toISOString().slice(0, 16).replace("T", " ");

export function renderTour(t: Tour, assets: { hljs: string; license: string }): string {
  const nav = t.steps
    .map((s, i) => `<li><button type="button" data-step="${i}"><span class="n">${i}</span><span>${s.severity ? `<span class="chip ${s.severity}">${SEVERITY_WORD[s.severity]}</span> ` : ""}${inline(s.title)}</span></button></li>`)
    .join("");
  const script = (s: string) => s.replace(/<\/script/gi, "<\\/script");
  return `<!doctype html>
<html lang="ko"><head><meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src data:; base-uri 'none'; form-action 'none'">
<meta name="referrer" content="no-referrer"><meta name="viewport" content="width=device-width">
<title>${esc(`${t.repo.split("/").pop()} #${t.number} 리뷰`)}</title><style>${CSS}</style></head>
<body><header><h1>${esc(t.repo.split("/").pop())} #${t.number} ${esc(t.title)}</h1>
<span class="meta">head <code>${esc(t.head.slice(0, 7))}</code> · base <code>${esc(t.base.slice(0, 7))}</code> · 리뷰 ${kst(t.reviewedAt)} KST · ${esc(t.verdict)}</span>
<span class="meta">${ghLink(t.url, "GitHub에서 열기")}</span></header>
<div class="tour"><nav><ol style="list-style:none;margin:0;padding:0">${nav}</ol></nav>
<main><div class="tools"><button type="button" id="prev">이전</button><button type="button" id="next">다음</button><span class="muted" id="pos"></span><button type="button" id="split">나란히 보기</button><span class="muted">← → 키로 이동</span></div>
${t.steps.map(stepHtml).join("\n")}</main></div>
<script>/* highlight.js 11.12.0 — BSD-3-Clause\n${script(assets.license)}*/\n${script(assets.hljs)}</script>
<script>${script(UI)}</script></body></html>
`;
}

// ---------------------------------------------------------------- files

export const TOUR_DIR = path.join(STATE_DIR, "review-tours");
const VENDOR = path.join(ROOT, "vendor", "pr-tour");

export function tourFile(repo: string, number: number, head: string): string {
  return path.join(TOUR_DIR, `${repo.split("/").pop()}-${number}-${head.slice(0, 7)}.html`);
}

export function cloneDir(repo: string): string {
  const [owner, name] = repo.split("/");
  return path.join(REVIEW_DIR, "repos", `${owner}__${name}`);
}

/** The PR's base commit: stored on newer results (pr.baseSha); older ones ask GitHub (read-only). */
export function prBase(repo: string, number: number, stored?: string): string {
  if (stored) return stored;
  return execFileSync("gh", ["api", `repos/${repo}/pulls/${number}`, "--jq", ".base.sha"], { encoding: "utf8", timeout: 60_000 }).trim();
}

export function writeTour(job: Pick<ReviewJob, "repo" | "number">, r: ReviewResult, opts: { dir?: string; base?: string; clone?: string } = {}): string {
  const clone = opts.clone ?? cloneDir(job.repo);
  const git: Git = (args) => execFileSync("git", args, { cwd: clone, encoding: "utf8", maxBuffer: 64 << 20, timeout: 60_000 });
  const base = prBase(job.repo, job.number, opts.base ?? (r.pr as { baseSha?: string }).baseSha);
  // The clone may not hold an old base (or a force-pushed head): fetch those two commits once, by sha.
  const missing = [base, r.pr.headSha].filter((sha) => {
    try {
      execFileSync("git", ["cat-file", "-e", `${sha}^{commit}`], { cwd: clone, stdio: "ignore", timeout: 10_000 });
      return false;
    } catch {
      return true;
    }
  });
  if (missing.length) git(["fetch", "--quiet", "--no-tags", "origin", ...missing]);
  const tour = buildTour(job, r, base, git);
  const html = renderTour(tour, {
    hljs: fs.readFileSync(path.join(VENDOR, "highlight.min.js"), "utf8"),
    license: fs.readFileSync(path.join(VENDOR, "highlight.LICENSE"), "utf8"),
  });
  const dir = opts.dir ?? TOUR_DIR;
  fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
  fs.chmodSync(dir, 0o700);
  const file = path.join(dir, path.basename(tourFile(job.repo, job.number, r.pr.headSha)));
  const tmp = `${file}.${process.pid}.tmp`;
  fs.writeFileSync(tmp, html, { mode: 0o600 });
  fs.renameSync(tmp, file);
  return file;
}
