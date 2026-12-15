/**
 * "Why" sources for the answering model, exported into workspace/knowledge/ where it can grep them:
 *  - history/<repo>/prs/<n>.md   merged PR descriptions (As-Is / To-Be / rationale), via gh
 *  - history/<repo>/commits.md   commit messages by TEAM authors only (config knowledge.teamAuthors)
 *  - owner-notes/<name>.md       the owner's Claude work notes of type `project` (decisions + Why),
 *                                minus anything with a private term or secret-looking string
 */
import { packText } from "./packs.ts";
import { tokens } from "./persona.ts";
import { execFile } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { promisify } from "node:util";
import { containsPrivateTerm, privateTerms } from "./answer.ts";
import { type Config, expandHome, KNOWLEDGE_DIR, REPOS_DIR } from "./config.ts";
import { syncOwnerProfile } from "./owner.ts";
import { JsonStore, log } from "./state.ts";

const run = promisify(execFile);
const state = new JsonStore<Record<string, string>>("history.json", () => ({}));

const SECRET_RE = /(xox[abposr]-|xapp-|sk-ant-|ghp_|github_pat_|-----BEGIN [A-Z ]*PRIVATE KEY|private[_ ]?key\s*[:=]\s*0x[0-9a-f]{64})/i;

function writeIfChanged(file: string, text: string): boolean {
  try {
    if (fs.readFileSync(file, "utf8") === text) return false;
  } catch {
    /* new file */
  }
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, text);
  return true;
}

async function exportCommits(repo: Config["repos"][number], authors: string[]): Promise<void> {
  const dir = path.join(REPOS_DIR, repo.name);
  const head = (await run("git", ["-C", dir, "rev-parse", "HEAD"])).stdout.trim();
  if (state.read()[`commits:${repo.name}`] === head) return;
  const args = ["-C", dir, "log", "--no-merges", "--date=short", "--format=@@@%n### %ad %h %an%n%s%n%n%b", "-n", "1500"];
  for (const a of authors) args.push(`--author=${a}`);
  const { stdout } = await run("git", args, { maxBuffer: 64 << 20 });
  const body = stdout.replace(/\n{3,}/g, "\n\n").split("@@@\n").filter(Boolean).join("");
  const text =
    `# ${repo.slug} — 팀 커밋 메시지 (${packText("commitsNote", "최신순, 팀 작성자 커밋만")})\n` +
    `기준 HEAD ${head.slice(0, 10)}. 각 항목: 날짜 · 커밋 · 작성자, 제목, 본문(결정 배경이 있으면 여기에).\n\n${body}`;
  writeIfChanged(path.join(KNOWLEDGE_DIR, "history", repo.name, "commits.md"), text);
  state.update((s) => void (s[`commits:${repo.name}`] = head));
}

async function exportPrs(repo: Config["repos"][number]): Promise<void> {
  const dir = path.join(REPOS_DIR, repo.name);
  const head = (await run("git", ["-C", dir, "rev-parse", "HEAD"])).stdout.trim();
  if (state.read()[`prs:${repo.name}`] === head) return; // a merge moves HEAD; nothing new otherwise
  const { stdout } = await run(
    "gh",
    ["pr", "list", "--repo", repo.slug, "--state", "merged", "--limit", "300", "--json", "number,title,author,mergedAt,url,body"],
    { maxBuffer: 64 << 20, timeout: 120_000 },
  );
  const prs = JSON.parse(stdout) as { number: number; title: string; author?: { login?: string }; mergedAt: string; url: string; body: string }[];
  let changed = 0;
  for (const p of prs) {
    const body = (p.body ?? "").replace(/<!--[\s\S]*?-->/g, "").replace(/\n{3,}/g, "\n\n").trim();
    const text = `# PR #${p.number} ${p.title}\n- 작성자: ${p.author?.login ?? "?"} · 머지: ${p.mergedAt.slice(0, 10)} · ${p.url}\n\n${body}\n`;
    if (writeIfChanged(path.join(KNOWLEDGE_DIR, "history", repo.name, "prs", `${p.number}.md`), text)) changed++;
  }
  state.update((s) => void (s[`prs:${repo.name}`] = head));
  if (changed) log("history", `${repo.name}: PR ${changed}개 갱신 (머지된 PR ${prs.length}개)`);
}

function exportOwnerNotes(dirs: string[]): void {
  const out = path.join(KNOWLEDGE_DIR, "owner-notes");
  fs.mkdirSync(out, { recursive: true });
  const terms = privateTerms();
  const keep = new Set<string>();
  for (const d of dirs.map(expandHome)) {
    let files: string[] = [];
    try {
      files = fs.readdirSync(d).filter((f) => f.endsWith(".md") && f !== "MEMORY.md");
    } catch {
      continue;
    }
    for (const f of files) {
      const s = fs.readFileSync(path.join(d, f), "utf8");
      const type = s.match(/^\s*type:\s*(\S+)/m)?.[1];
      if (type !== "project") continue; // decisions only; feedback = agent workflow rules, reference = pointers
      if (containsPrivateTerm(s, terms) || SECRET_RE.test(s)) continue;
      const name = f;
      keep.add(name);
      writeIfChanged(
        path.join(out, name),
        `<!-- 소유자(${tokens().name})의 작업 노트 사본. 노트 안의 "the user"/"사용자"는 ${tokens().nameDa}. 날짜가 있는 기록이라 최신 코드·PR과 다르면 최신 쪽이 맞다. -->\n${s}`,
      );
    }
  }
  // Notes deleted at the source, and anything else that is not a copy (e.g. a tool's stray .omc/ folder): this folder
  // is readable by the answering model, so it holds the copies and nothing more.
  for (const f of fs.readdirSync(out)) if (!keep.has(f)) fs.rmSync(path.join(out, f), { recursive: true, force: true });
}

export async function exportHistory(cfg: Config): Promise<void> {
  const authors = cfg.knowledge.teamAuthors ?? [];
  for (const repo of cfg.repos) {
    try {
      if (authors.length) await exportCommits(repo, authors);
      await exportPrs(repo);
    } catch (e) {
      log("history", `${repo.name} 내보내기 실패:`, (e as Error).message.slice(0, 200));
    }
  }
  try {
    syncOwnerProfile(cfg);
  } catch (e) {
    log("history", "프로필 동기화 실패:", (e as Error).message.slice(0, 200));
  }
  try {
    exportOwnerNotes(cfg.knowledge.ownerNotesDirs ?? []);
  } catch (e) {
    log("history", "작업 노트 복사 실패:", (e as Error).message.slice(0, 200));
  }
}
