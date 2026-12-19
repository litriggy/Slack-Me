/**
 * Pure checks for the PR-review pipeline, shared by the hooks (src/hooks/*-guard.ts), review.ts and tests.
 * Kept dependency-free on purpose: a hook process imports this and nothing else from the bot.
 */
import { createHash } from "node:crypto";

export const sha = (s: string) => createHash("sha256").update(s).digest("hex");

/** git subcommands the /code-review stage may run: read-only inspection of the PR checkout. */
const GIT_READ = new Set([
  "diff", "log", "show", "blame", "merge-base", "rev-parse", "status", "ls-files", "cat-file", "rev-list",
  "grep", "hash-object", "name-rev", "describe", "shortlog", "ls-tree", "for-each-ref", "symbolic-ref", "branch",
]);
/** `git branch` only in its listing forms. */
const BRANCH_READ = /^(--show-current|-a|-r|-l|--list|-v|-vv|--all|--remotes|--contains|--merged|--no-merged|--points-at|--format=.*|--sort=.*|--no-color|--color=never)$/;

export interface Segment {
  argv: string[];
  /** How this command is joined to the previous one ("start" for the first). */
  after: "start" | "|" | "||" | "&&" | ";";
}

/**
 * Split a command line into commands and words the way sh would for plain words, quotes, pipes and
 * `&& || ;`. Returns a reason string for anything this parser does not model exactly — expansions
 * ($, `, ~, globs-with-braces), redirections, subshells, background jobs, unquoted backslashes — so
 * what is checked is what runs.
 */
export function parseCommand(cmd: string): Segment[] | string {
  const segs: Segment[] = [];
  let argv: string[] = [];
  let cur = "";
  let has = false;
  let after: Segment["after"] = "start";
  const word = () => {
    if (has) argv.push(cur);
    cur = "";
    has = false;
  };
  const end = (sep: Segment["after"]): string | null => {
    word();
    if (!argv.length) return "빈 명령이 있습니다.";
    segs.push({ argv, after });
    argv = [];
    after = sep;
    return null;
  };
  for (let i = 0; i < cmd.length; i++) {
    const ch = cmd[i];
    if (ch === "'") {
      const j = cmd.indexOf("'", i + 1);
      if (j < 0) return "따옴표가 맞지 않습니다.";
      cur += cmd.slice(i + 1, j);
      has = true;
      i = j;
      continue;
    }
    if (ch === '"') {
      let j = i + 1;
      let s = "";
      for (; j < cmd.length && cmd[j] !== '"'; j++) {
        const c = cmd[j];
        if (c === "$" || c === "`") return "$ 와 ` 는 쓸 수 없습니다.";
        if (c === "\\" && (cmd[j + 1] === '"' || cmd[j + 1] === "\\")) {
          s += cmd[++j];
          continue;
        }
        s += c;
      }
      if (j >= cmd.length) return "따옴표가 맞지 않습니다.";
      cur += s;
      has = true;
      i = j;
      continue;
    }
    if (ch === " " || ch === "\t") {
      word();
      continue;
    }
    if (ch === "|") {
      const two = cmd[i + 1] === "|";
      const e = end(two ? "||" : "|");
      if (e) return e;
      if (two) i++;
      continue;
    }
    if (ch === "&") {
      if (cmd[i + 1] !== "&") return "& (백그라운드 실행)는 쓸 수 없습니다.";
      const e = end("&&");
      if (e) return e;
      i++;
      continue;
    }
    if (ch === ";") {
      const e = end(";");
      if (e) return e;
      continue;
    }
    if (ch === "{") {
      // Only reflog/upstream forms like HEAD@{1}, @{u}: bash brace expansion needs a comma or "..".
      const j = cmd.indexOf("}", i + 1);
      const inner = j < 0 ? "" : cmd.slice(i + 1, j);
      if (j < 0 || !/^[A-Za-z0-9_-]*$/.test(inner)) return "중괄호 확장은 쓸 수 없습니다.";
      cur += cmd.slice(i, j + 1);
      has = true;
      i = j;
      continue;
    }
    if ("`$<>()\\~\n\r}".includes(ch)) return `셸 문법 ${JSON.stringify(ch)} 은(는) 쓸 수 없습니다.`;
    cur += ch;
    has = true;
  }
  const e = end("start");
  if (e) return e;
  return segs;
}

/** A path that can point outside the checkout (absolute, home, or climbing up). */
const outsidePath = (x: string) => /^[/~]/.test(x) || x.includes("../") || x === "..";

function gitProblem(a: string[]): string | null {
  if (a[0] !== "git") return `git 읽기 명령만 허용됩니다 (받은 명령: ${a[0]}).`;
  if (!a[1] || !GIT_READ.has(a[1])) return `허용되지 않은 git 명령입니다: git ${a[1] ?? ""} (diff/log/show/blame/grep 등 읽기 명령만).`;
  for (const arg of a.slice(2)) {
    if (/^--no-i/.test(arg)) return "--no-index 는 저장소 밖 파일을 읽을 수 있어 막혀 있습니다.";
    if (/^--(output|ext-diff|textconv|exec|upload-pack|open-files-in-pager|config|git-dir|work-tree|contents)/.test(arg) || /^-O/.test(arg))
      return `허용되지 않은 옵션입니다: ${arg}`;
    // Values glued with "=" count too: --anything=/abs/path.
    const val = arg.includes("=") ? arg.slice(arg.indexOf("=") + 1) : "";
    if (outsidePath(arg) || (val && outsidePath(val))) return `체크아웃 밖 경로는 읽을 수 없습니다: ${arg}`;
  }
  if (a[1] === "branch" && !a.slice(2).every((x) => BRANCH_READ.test(x))) return "git branch 는 목록 보기만 허용됩니다.";
  return null;
}

/** Text filters allowed after a pipe: they read stdin only (no file arguments, no write options). */
function filterProblem(a: string[]): string | null {
  const [cmd, ...rest] = a;
  const only = (re: RegExp) => (rest.every((x) => re.test(x)) ? null : `${cmd} 옵션이 허용 범위 밖입니다: ${rest.join(" ")}`);
  switch (cmd) {
    case "head":
    case "tail":
      return only(/^(-n|-c|-?\d+|-n\d+|-c\d+|\+\d+)$/);
    case "wc":
      return only(/^-[lcwm]+$/);
    case "sort":
      return only(/^-[unrfbV]+$/);
    case "uniq":
      return only(/^-[cud]+$/);
    case "cut":
      return only(/^(-[dfc].*|\d[\d,-]*)$/);
    case "tr":
      return rest.length <= 3 ? null : "tr 인자가 너무 많습니다.";
    case "sed":
      return rest.length === 2 && rest[0] === "-n" && /^\d+(,\d+)?p$/.test(rest[1]) ? null : "sed 는 `sed -n N,Mp` 형태만 허용됩니다.";
    case "grep": {
      // stdin only: with -e the patterns are given, so no positional at all; without -e exactly one (the pattern).
      let positional = 0;
      let eCount = 0;
      for (let i = 0; i < rest.length; i++) {
        const x = rest[i];
        if (/^-[nivEFcowxhHsq]+$/.test(x) || /^--color=never$/.test(x)) continue;
        if (/^-[mABC]$/.test(x)) {
          if (!/^\d+$/.test(rest[++i] ?? "")) return "grep 숫자 옵션 값이 이상합니다.";
          continue;
        }
        if (/^-[mABC]\d+$/.test(x)) continue;
        if (x === "-e") {
          if (i + 1 >= rest.length) return "grep -e 뒤에 패턴이 없습니다.";
          i++;
          eCount++;
          continue;
        }
        if (x.startsWith("-")) return `grep 옵션 ${x} 은(는) 허용되지 않습니다.`;
        positional++;
      }
      const ok = eCount > 0 ? positional === 0 : positional === 1;
      return ok ? null : "grep 은 표준입력에서만 (파일 인자 없이) 쓸 수 있습니다.";
    }
    default:
      return `파이프 뒤에는 head/tail/sed -n/grep/wc/sort/uniq/cut/tr 만 쓸 수 있습니다 (받은 명령: ${cmd}).`;
  }
}

/**
 * Reason to block a Bash command in the /code-review stage, or null to allow it. The PR is untrusted
 * input, so the model may only read git data inside its checkout: every command is a read-only git
 * subcommand without options that read arbitrary files (`--no-index`), write files (`--output`) or run
 * programs (`-c`, `--ext-diff`, `-O`, `--exec`), and a pipe may only feed stdin-only text filters.
 */
export function reviewBashProblem(cmd: string): string | null {
  // Silencing stderr is the one redirection models use all the time; it reads and writes nothing.
  const segs = parseCommand(cmd.trim().replace(/(^|\s)2>\s?\/dev\/null(?=\s|$|[|;&])/g, "$1"));
  if (typeof segs === "string") return segs;
  for (const s of segs) {
    const why = s.after === "|" ? filterProblem(s.argv) : gitProblem(s.argv);
    if (why) return why;
  }
  return null;
}

/** What the docs guard expects the child to send: one insert of exactly this markdown. */
export interface DocsExpectation {
  docId: string;
  bodyId: string;
  anchorId?: string; // insert after this block; absent = end of the tab
  sha: string; // sha256 of the markdown content
  createdAt: number;
  used?: boolean;
}

/** Reason to block a Claude Docs tool call made by the append-only writer, or null to allow it. */
export function docsCallProblem(toolName: string, input: Record<string, unknown>, exp: DocsExpectation | null): string | null {
  if (toolName !== "mcp__claude_ai_Claude_Docs__update") return `${toolName} 은(는) 허용되지 않습니다 (update 한 번만).`;
  if (!exp || exp.used || Date.now() - exp.createdAt > 10 * 60_000) return "예정된 문서 쓰기가 없습니다.";
  const ref = input.ref as { object?: string; id?: string } | undefined;
  const container = input.container as { kind?: string; id?: string } | undefined;
  if (ref?.object !== "node" || ref.id !== exp.bodyId) return "다른 문서/탭에는 쓸 수 없습니다 (ref).";
  if (container?.kind !== "project" || container.id !== exp.docId) return "다른 문서에는 쓸 수 없습니다 (container).";
  let payload = input.payload as unknown;
  if (typeof payload === "string") {
    try {
      payload = JSON.parse(payload);
    } catch {
      return "payload JSON 파싱 실패";
    }
  }
  const ops = (payload as { ops?: unknown[] } | undefined)?.ops;
  if (!Array.isArray(ops) || ops.length !== 1) return "op 는 정확히 하나(insert)여야 합니다.";
  const op = ops[0] as {
    op?: string;
    side?: string;
    target?: { kind?: string; ids?: string[] };
    source?: { as?: string; from?: { kind?: string; content?: string }; blocks?: unknown };
  };
  if (op.op !== "insert") return "insert 만 허용됩니다.";
  const t = op.target;
  const okTarget = exp.anchorId
    ? t?.kind === "blocks" && t.ids?.length === 1 && t.ids[0] === exp.anchorId && op.side === "after"
    : t?.kind === "root" && op.side === "end";
  if (!okTarget) return "삽입 위치가 예정과 다릅니다.";
  if (op.source?.as !== "markdown" || op.source.from?.kind !== "inline" || op.source.blocks !== undefined)
    return "source 형식이 예정과 다릅니다 (inline markdown, chips 없음).";
  if (sha(String(op.source.from.content ?? "").trim()) !== exp.sha) return "본문이 주어진 텍스트와 다릅니다. 한 글자도 바꾸지 말고 그대로 보내세요.";
  return null;
}

/**
 * Reason an outgoing text (GitHub review, doc write-up, Slack summary) must not leave, or null.
 * `secrets` are the bot's own secret values (env tokens, key files); patterns catch common token shapes.
 */
export function egressProblem(text: string, secrets: string[], privateTerms: string[]): string | null {
  const t = text.toLowerCase();
  for (const term of privateTerms) {
    const k = term.trim().toLowerCase();
    if (k.length >= 3 && t.includes(k)) return "private-term";
  }
  for (const s of secrets) {
    const bare = s.trim().replace(/^0x/, "");
    if (bare.length >= 16 && text.includes(bare)) return "known-secret";
  }
  if (/-----BEGIN [A-Z ]*PRIVATE KEY-----/.test(text)) return "pem-private-key";
  if (/\b(xox[abposr]-[A-Za-z0-9-]{10,}|xapp-[A-Za-z0-9-]{10,}|sk-ant-[A-Za-z0-9_-]{16,}|gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{30,}|AKIA[0-9A-Z]{16})/.test(text))
    return "token-pattern";
  return null;
}

/** Right-side line ranges GitHub accepts review comments on, per file, from a unified diff. */
export function parseHunks(diff: string): Record<string, [number, number][]> {
  const out: Record<string, [number, number][]> = {};
  let file: string | null = null;
  for (const line of diff.split("\n")) {
    if (line.startsWith("+++ ")) {
      const p = line.slice(4).trim();
      file = p === "/dev/null" ? null : p.replace(/^b\//, "");
      continue;
    }
    const m = line.match(/^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@/);
    if (m && file) {
      const start = Number(m[1]);
      const len = m[2] === undefined ? 1 : Number(m[2]);
      if (len > 0) (out[file] ??= []).push([start, start + len - 1]);
    }
  }
  return out;
}

export function inHunk(anchors: Record<string, [number, number][]>, file: string, line?: number): boolean {
  if (!line) return false;
  return (anchors[file] ?? []).some(([a, b]) => line >= a && line <= b);
}

/** Diagram steps worth drawing: 2–6 non-empty steps, no stray Chinese characters (a model slip in Korean text). */
export function cleanFlow(steps?: string[] | null): string[] | undefined {
  const s = (steps ?? []).map((x) => String(x).trim()).filter(Boolean).slice(0, 6);
  return s.length >= 2 && !s.some((x) => /[\u3400-\u9fff\uf900-\ufaff]/.test(x)) ? s : undefined;
}

export function repoAllowed(slug: string, patterns: string[]): boolean {
  if (!/^[A-Za-z0-9._-]+\/[A-Za-z0-9._-]+$/.test(slug)) return false;
  const s = slug.toLowerCase();
  return patterns.some((p) => {
    const q = p.toLowerCase();
    return q.endsWith("/*") ? s.startsWith(q.slice(0, -1)) : s === q;
  });
}
