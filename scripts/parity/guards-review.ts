/**
 * Agent B vectors (public): review-guard.ts parseCommand / reviewBashProblem / docsCallProblem — the pure checks behind
 * the review-bash and docs hooks. Swift: SlackMeGuardsTests/GuardVectorTests (ReviewBash, DocsPolicy).
 * Date.now() is the exporter's fixed clock (ctx.now), so expectation ages are exact.
 */
import type { Json, ParityContext } from "../export-parity.ts";

export default async (v: ParityContext): Promise<void> => {
  if (v.mode !== "public") return;
  const G = await import("../../src/review-guard.ts");

  const commands = [
    // test/review.test.ts: allowed
    "git diff origin/HEAD...review/pr-7-a1b2c3d4 --stat",
    "git rev-parse review/pr-7-a1b2c3d4 && git diff origin/HEAD...review/pr-7-a1b2c3d4 --stat",
    "git show 1a2b3c4:src/app/service.ts | sed -n 25,70p; git show 1a2b3c4:src/app/a.ts | head -40",
    'git grep -n "OrderService\\|^import \\|loadItems(" 1a2b3c4 -- src/app/service.ts | head -60',
    "git log --oneline -5 2>/dev/null",
    "git show HEAD@{1} --stat",
    "git branch --show-current",
    "git log -p -- src/app/x.ts | grep -n -C 3 foo | wc -l",
    "git log -p | grep -n -e foo -e bar",
    "git log --format=%H -n 3 --since=2.weeks",
    // test/review.test.ts: blocked
    "git diff --no-index /dev/null /Users/x/.env", "git diff --no-ind a b", "cat /etc/passwd", "git -C / log", "git -c core.pager=sh log",
    "git log; rm -rf x", "git show HEAD:../../.env", "git log $(whoami)", "git log `id`", 'git log "$HOME"', "git log | cat /etc/passwd",
    "git log | grep x /etc/passwd", "git log | sed -n '1w /tmp/x'", "git diff --output=/tmp/x", "git grep -O x", "git log > /tmp/x",
    "git log < /etc/passwd", "git branch -D main", "git diff {--no-index,x} a b", "git log ~/.ssh", "git log & sleep 1", "sed -n 1p /etc/passwd",
    "git push origin main", "git fetch origin", "FOO=1 git log", "git log 'unterminated", "git log | grep -e x /Users/x/.env",
    "git log | grep x /Users/x/.env", "git log | grep -l x", "git blame --contents=/Users/x/.env src/app/service.ts",
    "git blame --contents /Users/x/.env src/app/service.ts", "git log -1 --format=x --foo=~/.ssh/id_rsa", "git log -1 --output=out.txt",
    // quotes and words
    "git log 'a b'", 'git log "a\\"b"', 'git log "a\\\\b"', 'git log "a\\nb"', "git log ''", "git ''", "''", 'git log ""', 'git log "x', 'git log "`x`"',
    "git log 'a'\"b\"c", "git\tlog", "  git log  ", "", "   ", "\t",
    // joins
    "git log||git show", "git log | | head", "git log;", "; git log", "git log && && git show", "git log &", "git log&&git show", "git log|head",
    "git log ||", "git log |", "git log;;git show",
    // braces and shell syntax
    "git show @{u}", "git show HEAD@{-1}", "git log {a,b}", "git log {", "git log }", "git show HEAD@{1}x{2}", "git log (x)", "git log a~1",
    "git log \\", "git log a\rb", "git log a\nb", "git log >x", "git log 2>&1",
    // the 2>/dev/null allowance
    "git log 2>/dev/null|head", "git log 2> /dev/null", "git log 2>/dev/nullx", "2>/dev/null git log", "git log 2>/dev/null;git show",
    "git log 2>/dev/null 2>/dev/null", "git log 2>/dev/null&&git show", "git log 1>/dev/null",
    // git options and paths
    "git log --no-index", "git diff --ext-diff", "git diff --textconv", "git log --exec=x", "git log --upload-pack=x", "git grep --open-files-in-pager=x y",
    "git log --config=x", "git log --git-dir=x", "git log --work-tree=x", "git log -Ox", "git log -c", "git log /abs", "git log x/../y", "git log ..",
    "git log --x=../y", "git log --x=/abs", "git log a=b/../c", "git log a=", "git show ../", "git show HEAD:a/..b", "git log -- ./x",
    "git status", "git ls-files", "git cat-file -p HEAD", "git rev-list --count HEAD", "git hash-object x", "git name-rev HEAD", "git describe --tags",
    "git shortlog -sn", "git ls-tree HEAD", "git for-each-ref", "git symbolic-ref HEAD", "git merge-base a b", "git blame -L 1,5 x", "git stash list",
    "git checkout x", "git config user.name", "git", "git LOG",
    // branch listing forms
    "git branch", "git branch -a -r", "git branch -vv", "git branch --list", "git branch --contains abc", "git branch -d x", "git branch --sort=-committerdate",
    "git branch --format=x", "git branch --list 'feat*'", "git branch --color=always", "git branch --no-color", "git branch new-name",
    // filters after a pipe
    "git log | head -n 5", "git log | head -5", "git log | head +5", "git log | head -c5", "git log | head -n5", "git log | head --lines=5",
    "git log | tail -f", "git log | tail -n 3", "git log | wc -l", "git log | wc -L", "git log | sort -u -r", "git log | sort -k2", "git log | uniq -c",
    "git log | cut -d: -f1", "git log | cut -f1,2", "git log | cut 1-3", "git log | tr a b", "git log | tr a b c d", "git log | sed -n 1p",
    "git log | sed -n 1,5p", "git log | sed -n '1,5p'", "git log | sed -n 1,5p x", "git log | sed 1p", "git log | grep -n foo", "git log | grep -e",
    "git log | grep -m 5 x", "git log | grep -m x y", "git log | grep -m5 x", "git log | grep -A3 x", "git log | grep --color=never x",
    "git log | grep --color=always x", "git log | grep -r x", "git log | grep x y", "git log | grep", "git log | grep -e x y", "git log | grep -c -e x",
    "git log | awk '{print}'", "git log | xargs rm", "git log | cat", "git log | less", "git log | head | git show", "git log | head || cat x",
    // first word not git
    "ls", "env git log", "sudo git log", "GIT_DIR=x git log",
    // unicode
    "git log 한글", 'git log "😀"', "git show 😀:a.ts", "git log ü/../x", "git log 'é'", "git log --author=김",
  ];
  for (const cmd of commands) {
    const segs = G.parseCommand(cmd);
    v.add("guards-reviewbash", "parseCommand", { cmd }, typeof segs === "string" ? { problem: segs } : { segments: segs as unknown as Json });
    v.add("guards-reviewbash", "reviewBashProblem", { cmd }, G.reviewBashProblem(cmd));
  }

  // docsCallProblem: the TS test's cases plus the JS semantics the port keeps (duck typing, truthiness, throws).
  const content = "## example-repo #7 · x\n\n| a | b |\n| --- | --- |";
  const exp = { docId: "doc1", bodyId: "node1", anchorId: "s.21", sha: G.sha(content), createdAt: v.now };
  const expRoot = { docId: "doc1", bodyId: "node1", sha: G.sha(content), createdAt: v.now };
  const op = { op: "insert", target: { kind: "blocks", ids: ["s.21"] }, side: "after", source: { from: { kind: "inline", content }, as: "markdown" } };
  const rootOp = { op: "insert", target: { kind: "root" }, side: "end", source: { from: { kind: "inline", content: `  ${content}\n` }, as: "markdown" } };
  const input = (ops: unknown, extra: Record<string, unknown> = {}) => ({
    ref: { object: "node", id: "node1" },
    engine: "prose",
    container: { kind: "project", id: "doc1" },
    payload: { ops },
    ...extra,
  });
  const U = "mcp__claude_ai_Claude_Docs__update";
  const cases: [string, unknown, unknown, unknown][] = [
    ["good", U, input([op]), exp],
    ["payload as a string", U, { ...input([op]), payload: JSON.stringify({ ops: [op] }) }, exp],
    ["payload string not JSON", U, { ...input([op]), payload: "{bad" }, exp],
    ["payload string of a string", U, { ...input([op]), payload: '"x"' }, exp],
    ["delete", "mcp__claude_ai_Claude_Docs__delete", input([op]), exp],
    ["batch", "mcp__claude_ai_Claude_Docs__batch", input([op]), exp],
    ["tool undefined", undefined, input([op]), exp],
    ["tool null", null, input([op]), exp],
    ["other container", U, input([op], { container: { kind: "project", id: "other" } }), exp],
    ["container kind", U, input([op], { container: { kind: "doc", id: "doc1" } }), exp],
    ["no container", U, input([op], { container: undefined }), exp],
    ["other ref", U, input([op], { ref: { object: "node", id: "other" } }), exp],
    ["ref object", U, input([op], { ref: { object: "tab", id: "node1" } }), exp],
    ["ref null", U, input([op], { ref: null }), exp],
    ["edited text", U, input([{ ...op, source: { from: { kind: "inline", content: `${content}\n추가` }, as: "markdown" } }]), exp],
    ["trimmed text matches", U, input([{ ...op, source: { from: { kind: "inline", content: `\n ${content} \n` }, as: "markdown" } }]), exp],
    ["two ops", U, input([op, op]), exp],
    ["no ops", U, input([]), exp],
    ["ops not an array", U, input("x"), exp],
    ["payload missing", U, { ...input([op]), payload: undefined }, exp],
    ["replace", U, input([{ ...op, op: "replace" }]), exp],
    ["op null (throws)", U, input([null]), exp],
    ["op a string", U, input(["insert"]), exp],
    ["used", U, input([op]), { ...exp, used: true }],
    ["used 1 (truthy)", U, input([op]), { ...exp, used: 1 }],
    ["used false", U, input([op]), { ...exp, used: false }],
    ["stale", U, input([op]), { ...exp, createdAt: v.now - 11 * 60_000 }],
    ["just in time", U, input([op]), { ...exp, createdAt: v.now - 10 * 60_000 }],
    ["createdAt missing (NaN never expires)", U, input([op]), { ...exp, createdAt: undefined }],
    ["createdAt a string", U, input([op]), { ...exp, createdAt: String(v.now) }],
    ["no expectation", U, input([op]), null],
    ["expectation a number", U, input([op]), 5],
    ["wrong side", U, input([{ ...op, side: "before" }]), exp],
    ["two ids", U, input([{ ...op, target: { kind: "blocks", ids: ["s.21", "s.22"] } }]), exp],
    ["ids a one-char string", U, input([{ ...op, target: { kind: "blocks", ids: "s" } }]), { ...exp, anchorId: "s" }],
    ["ids array-like object", U, input([{ ...op, target: { kind: "blocks", ids: { length: 1, 0: "s.21" } } }]), exp],
    ["root target without anchor", U, input([rootOp]), expRoot],
    ["root target with an anchor expected", U, input([rootOp]), exp],
    ["anchor empty string means root", U, input([rootOp]), { ...expRoot, anchorId: "" }],
    ["blocks present", U, input([{ ...op, source: { ...op.source, blocks: [] } }]), exp],
    ["blocks null", U, input([{ ...op, source: { ...op.source, blocks: null } }]), exp],
    ["source as text", U, input([{ ...op, source: { ...op.source, as: "text" } }]), exp],
    ["from kind file", U, input([{ ...op, source: { as: "markdown", from: { kind: "file", content } } }]), exp],
    ["content a number", U, input([{ ...op, source: { as: "markdown", from: { kind: "inline", content: 5 } } }]), { ...exp, sha: G.sha("5") }],
    ["content missing", U, input([{ ...op, source: { as: "markdown", from: { kind: "inline" } } }]), { ...exp, sha: G.sha("") }],
  ];
  for (const [name, tool, inp, e] of cases)
    v.add("guards-docs", "docsCallProblem", { name, tool: (tool ?? null) as Json, toolUndefined: tool === undefined, input: inp as Json, exp: (e ?? null) as Json }, v.attempt(() => G.docsCallProblem(tool as string, inp as Record<string, unknown>, e as never)));
};
