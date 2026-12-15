/**
 * PreToolUse hook (matcher mcp__claude-artifacts__.*) for the review-site publisher session. It may look up the
 * configured artifact and publish exactly the rendered page file to it, once; nothing else.
 * argv[2] = expectation file {slug, path, sha, createdAt, used?} written by src/site-publish.ts.
 * Fails closed: Claude Code treats any exit code but 2 as "go ahead", so every error exits 2.
 */
import { createHash } from "node:crypto";
import fs from "node:fs";

function block(reason: string): never {
  process.stderr.write(`site-guard: ${reason}`);
  process.exit(2);
}

try {
  let raw = "";
  for await (const c of process.stdin) raw += c;
  const ev = JSON.parse(raw) as { tool_name: string; tool_input: Record<string, any> };
  const file = process.argv[2] ?? "";
  const exp = JSON.parse(fs.readFileSync(file, "utf8")) as { slug: string; path: string; sha: string; createdAt: number; uses?: number };
  const tool = ev.tool_name.replace(/^mcp__claude-artifacts__/, "");
  const i = ev.tool_input ?? {};
  if (tool === "guide") process.exit(0);
  if (tool === "get_artifact" || tool === "list_files") {
    if (String(i.slug ?? "") !== exp.slug) block("정해진 artifact만 조회할 수 있습니다.");
    process.exit(0);
  }
  if (tool !== "publish_files") block(`${tool} 은(는) 허용되지 않습니다.`);
  // Two tries: the first may be refused with a version conflict, after which the session re-reads and retries.
  if ((exp.uses ?? 0) >= 2 || Date.now() - exp.createdAt > 15 * 60_000) block("예정된 게시가 없습니다.");
  if (String(i.slug ?? "") !== exp.slug) block("다른 artifact에는 게시할 수 없습니다.");
  const files = Array.isArray(i.files) ? i.files : [];
  if (files.length !== 1 || files[0]?.as !== "index.html" || files[0]?.path !== exp.path) block("정해진 파일(index.html) 하나만 게시할 수 있습니다.");
  if (i.remove !== undefined || (i.mode !== undefined && i.mode !== "patch") || i.title !== undefined || i.icon !== undefined || i.contract !== undefined)
    block("파일 외의 변경(remove/mode/title/icon/contract)은 허용되지 않습니다.");
  const now = createHash("sha256").update(fs.readFileSync(exp.path)).digest("hex");
  if (now !== exp.sha) block("게시할 파일이 렌더링 이후 바뀌었습니다.");
  fs.writeFileSync(file, JSON.stringify({ ...exp, uses: (exp.uses ?? 0) + 1 }), { mode: 0o600 });
  process.exit(0);
} catch (e) {
  block(`가드 오류라 막았습니다: ${(e as Error).message}`);
}
