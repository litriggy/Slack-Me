/**
 * History export vectors (agent D) → knowledge-history.jsonl: the real history.ts exportHistory with recording git/gh
 * stubs on PATH, over several runs (first export, unchanged HEAD, a new HEAD, a failing gh, a bad PR). Each vector: the
 * git and gh argv, knowledge/history/**, knowledge/owner-notes/** (notes under {home}) and state/history.json.
 */
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import type { Json, ParityContext } from "../export-parity.ts";
import { placeholders, Restore, Stubs, textOrNull, treeJson, withTerms } from "./knowledge-harness.ts";

export default async (v: ParityContext): Promise<void> => {
  if (v.mode !== "public") return;
  const H = await import("../../src/history.ts");
  const { KNOWLEDGE_DIR, loadConfig } = await import("../../src/config.ts");
  const ph = placeholders(v);
  const F = "knowledge-history";
  const histDir = path.join(KNOWLEDGE_DIR, "history");
  const notesOut = path.join(KNOWLEDGE_DIR, "owner-notes");
  const profileOut = path.join(KNOWLEDGE_DIR, "owner-profile");
  const stateFile = path.join(v.stateDir, "history.json");
  const notesHome = path.join(os.homedir(), "parity-notes");
  const restore = new Restore();
  restore.save(histDir, notesOut, profileOut, stateFile, notesHome);
  const stubs = new Stubs();
  stubs.cli("git", 'case "$3" in rev-parse) cat "$d/head";; log) cat "$d/log";; *) echo "unexpected git $3" >&2; exit 3;; esac');
  stubs.cli("gh", 'if [ -f "$d/fail" ]; then echo "gh: not logged in" >&2; exit 1; fi; cat "$d/prs"');
  try {
    const cfg = loadConfig();
    const notes: Record<string, string> = {
      "decision-a.md": "---\nname: 캐시 결정\ntype: project\n---\n캐시는 매번 조회로 바꾼다. **Why:** 정합성\n",
      "decision-b.md": "  type:   project  \n두 번째 결정\n",
      "feedback.md": "---\ntype: feedback\n---\n리뷰 규칙\n",
      "MEMORY.md": "type: project\n색인\n",
      "plural.md": "type: projects\n아님\n",
      "private.md": "type: project\nZZnotes 사이드 프로젝트\n",
      "secret.md": `type: project\n키 ${["sk", "ant"].join("-")}-FAKEaaaaaaaaaaaaaaaaaaaa\n`,
      "notes.txt": "type: project\n",
    };
    const log =
      "@@@\n### 2026-01-12 abc1234 Alex\n캐시 제거\n\n이유: 정합성\n\n\n\n\n@@@\n### 2026-01-11 def5678 Kim Lee\n로그 정리\n\n\n@@@\n### 2026-01-10 0123456 Alex\n제목만\n\n\n";
    const prs = (extra: Json[] = []): string =>
      JSON.stringify([
        {
          number: 12,
          title: "캐시 제거",
          author: { login: "kim" },
          mergedAt: "2026-01-10T10:00:00Z",
          url: "https://github.com/example-org/example-repo/pull/12",
          body: "## As-Is\n<!-- template -->\n매번 캐시\n\n\n\n## To-Be\n변경 <!-- multi\nline --> 끝\n",
        },
        { number: 13, title: "작성자 없음", mergedAt: "2026-01-11T00:00:00Z", url: "https://github.com/example-org/example-repo/pull/13", body: null },
        { number: 14, title: "login 없음", author: {}, mergedAt: "2026-01-12", url: "https://github.com/example-org/example-repo/pull/14", body: "  공백  \n" },
        ...extra,
      ]);
    type Run = { name: string; head: string; log: string; prs: string; ghFails: boolean; authors: string[]; terms: string[]; notes: Record<string, string>; noteDirs: string[]; stale: string[] };
    const runs: Run[] = [
      { name: "first export", head: `${"a".repeat(40)}\n`, log, prs: prs(), ghFails: false, authors: ["Alex", "Kim Lee"], terms: ["zznotes"], notes, noteDirs: [], stale: ["old.md", ".omc/x.json"] },
      { name: "same HEAD", head: `${"a".repeat(40)}\n`, log: "", prs: "[]", ghFails: false, authors: ["Alex", "Kim Lee"], terms: ["zznotes"], notes, noteDirs: [], stale: [] },
      {
        name: "new HEAD, changed PR",
        head: `${"b".repeat(40)}\n`,
        log: "@@@\n### 2026-01-13 9999999 Alex\n새 커밋\n\n",
        prs: prs([{ number: 15, title: "새 PR", author: { login: "lee" }, mergedAt: "2026-01-13T00:00:00Z", url: "https://github.com/example-org/example-repo/pull/15", body: "본문" }]),
        ghFails: false,
        authors: [],
        terms: [],
        notes: { "decision-a.md": notes["decision-a.md"] },
        noteDirs: [],
        stale: [],
      },
      { name: "gh fails", head: `${"c".repeat(40)}\n`, log, prs: "[]", ghFails: true, authors: ["Alex"], terms: [], notes: {}, noteDirs: [], stale: [] },
      {
        name: "bad PR, notes dir with a folder",
        head: `${"d".repeat(40)}\n`,
        log,
        prs: prs([{ number: 16, title: "mergedAt 없음", url: "u16", body: "x" }, { number: 17, title: "뒤", mergedAt: "2026-01-14", url: "u17", body: "y" }]),
        ghFails: false,
        authors: ["Alex"],
        terms: [],
        notes: { "a.md": "type: project\nA\n" },
        noteDirs: ["dir.md"],
        stale: ["keep-me-if-aborted.md"],
      },
    ];
    for (const r of runs) {
      stubs.file("git", "head", r.head);
      stubs.file("git", "log", r.log);
      stubs.file("gh", "prs", r.prs);
      fs.rmSync(path.join(stubs.recDir("gh"), "fail"), { force: true });
      if (r.ghFails) stubs.file("gh", "fail", "1");
      fs.rmSync(notesHome, { recursive: true, force: true });
      fs.mkdirSync(notesHome, { recursive: true });
      for (const [k, t] of Object.entries(r.notes)) fs.writeFileSync(path.join(notesHome, k), t);
      for (const d of r.noteDirs) fs.mkdirSync(path.join(notesHome, d));
      for (const s of r.stale) {
        fs.mkdirSync(path.dirname(path.join(notesOut, s)), { recursive: true });
        fs.writeFileSync(path.join(notesOut, s), "stale");
      }
      const c = { ...cfg, knowledge: { ...cfg.knowledge, teamAuthors: r.authors, ownerNotesDirs: ["~/parity-notes", "~/parity-notes-missing"], ownerProfileFiles: [] } };
      await withTerms(r.terms, () => stubs.use(() => H.exportHistory(c)));
      const git = stubs.take("git").map((x) => x.argv);
      const gh = stubs.take("gh").map((x) => x.argv);
      v.add(F, "exportHistory", r as unknown as Json, ph.strip({ git, gh, history: treeJson(histDir), notes: treeJson(notesOut), state: textOrNull(stateFile) }));
    }
  } finally {
    stubs.remove();
    restore.restore();
  }
};
