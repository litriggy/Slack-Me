/**
 * Agent B vectors (public): the TS hook scripts themselves (send-guard, docs-guard, site-guard, site-result,
 * review-bash-guard), run exactly as Claude Code runs them — guardCommand(HOOKS.x) / nodeScript through /bin/sh, the
 * event JSON on stdin — against the exporter's scratch data root (fixture config) and state dir. Each records the exit
 * code, stderr, and what the hook left behind (outbox `used` flags, the rewritten expectation, the result file).
 * Swift: SlackMeGuardsTests/GuardVectorTests runs GuardCLI with the same inputs.
 *
 * The hooks are separate processes on the REAL clock (the exporter's fixed Date.now does not reach them), so every
 * time is an AGE relative to "now" (ageMs), materialised with the real clock right before the run, and every time a
 * hook writes is masked ("<at>", "<createdAt>", the verify log's ISO stamp).
 */
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import type { Json, ParityContext } from "../export-parity.ts";

const realNow = () => new Date().getTime(); // `new Date()` reads the real clock even with Date.now patched

export default async (v: ParityContext): Promise<void> => {
  if (v.mode !== "public") return;
  const { guardCommand, nodeScript, HOOKS } = await import("../../src/hookcmd.ts");
  const { digest } = await import("../../src/outbox.ts");
  const outboxFile = path.join(v.stateDir, "outbox.json");
  const verifyLog = path.join(v.stateDir, "guard-verify.log");
  const run = (command: string, stdin: string, env: Record<string, string> = {}) => {
    const r = spawnSync("/bin/sh", ["-c", command], { input: stdin, env: { ...process.env, ...env }, encoding: "utf8", timeout: 60_000 });
    return { code: r.status ?? -1, stderr: v.normalizeArgv([r.stderr ?? ""])[0] };
  };
  const ev = (input: Json): string => JSON.stringify(input);

  // ---------------------------------------------------------------- send-guard
  type Entry = { channel: string; threadTs: string; text: string; ageMs: number; used?: boolean };
  const sendTool = (tool_input: Json, tool = "slack_send_message") => ev({ tool_name: `mcp__claude_ai_Slack__${tool}`, tool_input });
  const A: Entry = { channel: "C0FAKECHAN1", threadTs: "111.222", text: "guard vector", ageMs: 60_000 };
  const D: Entry = { channel: "D0FAKEDM123", threadTs: "", text: "dm vector", ageMs: 60_000 };
  const sends: [string, Entry[], string, Record<string, string>][] = [
    ["exact", [A], sendTool({ channel_id: "C0FAKECHAN1", thread_ts: "111.222", message: "guard vector" }), {}],
    ["trimmed", [A], sendTool({ channel_id: "C0FAKECHAN1", thread_ts: "111.222", message: "  guard vector \n" }), {}],
    ["altered", [A], sendTool({ channel_id: "C0FAKECHAN1", thread_ts: "111.222", message: "guard vector (edited)" }), {}],
    ["other channel", [A], sendTool({ channel_id: "C0FAKEOTHR1", thread_ts: "111.222", message: "guard vector" }), {}],
    ["second allowlisted channel, no entry", [A], sendTool({ channel_id: "C0FAKECHAN2", thread_ts: "111.222", message: "guard vector" }), {}],
    ["not in thread", [A], sendTool({ channel_id: "C0FAKECHAN1", message: "guard vector" }), {}],
    ["empty thread_ts", [A], sendTool({ channel_id: "C0FAKECHAN1", thread_ts: "", message: "guard vector" }), {}],
    ["thread_ts 0", [A], sendTool({ channel_id: "C0FAKECHAN1", thread_ts: 0, message: "guard vector" }), {}],
    ["numeric thread_ts", [A], sendTool({ channel_id: "C0FAKECHAN1", thread_ts: 111.222, message: "guard vector" }), {}],
    ["other thread", [A], sendTool({ channel_id: "C0FAKECHAN1", thread_ts: "111.223", message: "guard vector" }), {}],
    ["user id", [A], sendTool({ channel_id: "U0FAKEUSER1", thread_ts: "111.222", message: "guard vector" }), {}],
    ["short D id", [A], sendTool({ channel_id: "D0FAKE", message: "dm vector" }), {}],
    ["lowercase d", [D], sendTool({ channel_id: "d0fakedm123", message: "dm vector" }), {}],
    ["broadcast", [A], sendTool({ channel_id: "C0FAKECHAN1", thread_ts: "111.222", message: "guard vector", reply_broadcast: true }), {}],
    ["broadcast false", [A], sendTool({ channel_id: "C0FAKECHAN1", thread_ts: "111.222", message: "guard vector", reply_broadcast: false }), {}],
    ["broadcast 'false'", [A], sendTool({ channel_id: "C0FAKECHAN1", thread_ts: "111.222", message: "guard vector", reply_broadcast: "false" }), {}],
    ["draft", [A], sendTool({ channel_id: "C0FAKECHAN1", thread_ts: "111.222", message: "guard vector", draft_id: "Dr0FAKE" }), {}],
    ["broadcast and draft", [A], sendTool({ channel_id: "C0FAKECHAN1", thread_ts: "111.222", message: "guard vector", draft_id: "x", reply_broadcast: 1 }), {}],
    ["used entry", [{ ...A, used: true }], sendTool({ channel_id: "C0FAKECHAN1", thread_ts: "111.222", message: "guard vector" }), {}],
    ["expired entry", [{ ...A, ageMs: 31 * 60_000 }], sendTool({ channel_id: "C0FAKECHAN1", thread_ts: "111.222", message: "guard vector" }), {}],
    ["29 minutes old", [{ ...A, ageMs: 29 * 60_000 }], sendTool({ channel_id: "C0FAKECHAN1", thread_ts: "111.222", message: "guard vector" }), {}],
    ["first of two equal entries", [A, A], sendTool({ channel_id: "C0FAKECHAN1", thread_ts: "111.222", message: "guard vector" }), {}],
    ["DM top-level", [D], sendTool({ channel_id: "D0FAKEDM123", message: "dm vector" }), {}],
    ["DM in a thread (entry has none)", [D], sendTool({ channel_id: "D0FAKEDM123", thread_ts: "1.2", message: "dm vector" }), {}],
    ["DM altered", [D], sendTool({ channel_id: "D0FAKEDM123", message: "dm vector!" }), {}],
    ["no message", [A], sendTool({ channel_id: "C0FAKECHAN1", thread_ts: "111.222" }), {}],
    ["message a number", [{ ...A, text: "5" }], sendTool({ channel_id: "C0FAKECHAN1", thread_ts: "111.222", message: 5 }), {}],
    ["channel a number", [A], sendTool({ channel_id: 5, thread_ts: "111.222", message: "guard vector" }), {}],
    ["channel an array", [A], sendTool({ channel_id: ["C0FAKECHAN1"], thread_ts: "111.222", message: "guard vector" }), {}],
    ["kelvin lookalike", [A], sendTool({ channel_id: "C0FA\u212aECHAN1", thread_ts: "111.222", message: "guard vector" }), {}],
    ["verify MATCH", [A], sendTool({ channel_id: "C0FAKECHAN1", thread_ts: "111.222", message: "guard vector" }), { SEND_GUARD_VERIFY: "1" }],
    ["verify MISMATCH", [A], sendTool({ channel_id: "C0FAKECHAN1", thread_ts: "111.222", message: "other" }), { SEND_GUARD_VERIFY: "1" }],
    ["verify with a policy problem", [A], sendTool({ channel_id: "C0FAKECHAN1", message: "guard vector" }), { SEND_GUARD_VERIFY: "1" }],
    ["verify 'true' is not verify", [A], sendTool({ channel_id: "C0FAKECHAN1", thread_ts: "111.222", message: "guard vector" }), { SEND_GUARD_VERIFY: "true" }],
    ["read", [A], sendTool({}, "slack_read_thread"), {}],
    ["search read", [], sendTool({ query: "x" }, "slack_search_public"), {}],
    ["reaction write", [A], sendTool({}, "slack_add_reaction"), {}],
    ["draft tool", [A], sendTool({}, "slack_send_message_draft"), {}],
    ["bare read name", [], ev({ tool_name: "slack_read_channel", tool_input: {} }), {}],
    ["other server", [A], ev({ tool_name: "mcp__other__slack_send_message", tool_input: {} }), {}],
    ["no tool_input", [A], ev({ tool_name: "mcp__claude_ai_Slack__slack_send_message" }), {}],
    ["tool_input null", [A], ev({ tool_name: "mcp__claude_ai_Slack__slack_send_message", tool_input: null }), {}],
    ["tool_input a string", [A], ev({ tool_name: "mcp__claude_ai_Slack__slack_send_message", tool_input: "C0FAKECHAN1" }), {}],
    ["tool_name missing", [A], ev({ tool_input: {} }), {}],
    ["tool_name null", [A], ev({ tool_name: null }), {}],
    ["tool_name a number", [A], ev({ tool_name: 7 }), {}],
    ["event null", [A], "null", {}],
    ["event a number", [A], "5", {}],
    ["empty stdin", [A], "", {}],
    ["garbage", [A], "garbage", {}],
  ];
  for (const [name, entries, stdin, env] of sends) {
    const t = realNow();
    fs.writeFileSync(outboxFile, JSON.stringify(entries.map((e) => ({ channel: e.channel, threadTs: e.threadTs, sha: digest(e.text), createdAt: t - e.ageMs, used: e.used ?? false })), null, 2));
    fs.rmSync(verifyLog, { force: true });
    const r = run(guardCommand(HOOKS.send), stdin, env);
    const after = JSON.parse(fs.readFileSync(outboxFile, "utf8")) as { used: boolean }[];
    const log = fs.existsSync(verifyLog) ? fs.readFileSync(verifyLog, "utf8").split("\n").filter(Boolean).map((l) => l.slice(l.indexOf(" ") + 1)) : [];
    v.add("guards-hooks", "send", { name, entries: entries as unknown as Json, stdin, env }, { ...r, used: after.map((e) => e.used), verifyLog: log });
  }
  fs.rmSync(outboxFile, { force: true });
  fs.rmSync(verifyLog, { force: true });

  // ---------------------------------------------------------------- docs-guard
  const docsFile = path.join(v.stateDir, "docs-expect.json");
  const content = "## example-repo #7 · x";
  const sha = (s: string) => createHash("sha256").update(s).digest("hex");
  const docOp = { op: "insert", target: { kind: "root" }, side: "end", source: { from: { kind: "inline", content: ` ${content} ` }, as: "markdown" } };
  const docInput = { ref: { object: "node", id: "node1" }, container: { kind: "project", id: "doc1" }, payload: { ops: [docOp] } };
  const docEv = (tool_input: unknown, tool = "mcp__claude_ai_Claude_Docs__update") => ev({ tool_name: tool, tool_input: tool_input as Json });
  // The expectation file's exact text, createdAt left as __CREATED__ (= realNow - ageMs at run time); null = no file.
  const tpl = (o: Record<string, unknown>) => JSON.stringify({ ...o, createdAt: 0 }).replace('"createdAt":0', '"createdAt":__CREATED__');
  const baseExp = { docId: "doc1", bodyId: "node1", sha: sha(content) };
  const docs: [string, string | null, number, string, boolean][] = [
    ["allowed once", tpl(baseExp), 60_000, docEv(docInput), true],
    ["extra fields kept in the rewrite", tpl({ ...baseExp, extra: "kept", used: false }), 60_000, docEv(docInput), true],
    ["used", tpl({ ...baseExp, used: true }), 60_000, docEv(docInput), true],
    ["stale", tpl(baseExp), 11 * 60_000, docEv(docInput), true],
    ["no file", null, 0, docEv(docInput), true],
    ["file not JSON", "{bad", 0, docEv(docInput), true],
    ["file null", "null", 0, docEv(docInput), true],
    ["no DOCS_EXPECT_FILE", tpl(baseExp), 60_000, docEv(docInput), false],
    ["other tool", tpl(baseExp), 60_000, docEv(docInput, "mcp__claude_ai_Claude_Docs__read"), true],
    ["tool missing", tpl(baseExp), 60_000, ev({ tool_input: docInput }), true],
    ["no tool_input", tpl(baseExp), 60_000, ev({ tool_name: "mcp__claude_ai_Claude_Docs__update" }), true],
    ["event null", tpl(baseExp), 60_000, "null", true],
    ["garbage", tpl(baseExp), 60_000, "garbage", true],
    ["edited text", tpl(baseExp), 60_000, docEv({ ...docInput, payload: { ops: [{ ...docOp, source: { from: { kind: "inline", content: "x" }, as: "markdown" } }] } }), true],
  ];
  for (const [name, file, ageMs, stdin, withEnv] of docs) {
    fs.rmSync(docsFile, { force: true });
    if (file !== null) fs.writeFileSync(docsFile, file.replace("__CREATED__", String(realNow() - ageMs)), { mode: 0o600 });
    const r = run(guardCommand(HOOKS.docs), stdin, withEnv ? { DOCS_EXPECT_FILE: docsFile } : {});
    const after = fs.existsSync(docsFile) ? fs.readFileSync(docsFile, "utf8").replace(/"createdAt":-?\d+/, '"createdAt":"<createdAt>"') : null;
    v.add("guards-hooks", "docs", { name, file, ageMs, stdin, withEnv }, { ...r, after });
  }
  fs.rmSync(docsFile, { force: true });

  // ---------------------------------------------------------------- site-guard
  const siteFile = path.join(v.stateDir, "site-expect.json");
  const page = path.join(v.stateDir, "site-page", "index.html");
  fs.mkdirSync(path.dirname(page), { recursive: true });
  const html = "<html>page</html>";
  const siteEv = (tool: string, tool_input: unknown) => ev({ tool_name: `mcp__claude-artifacts__${tool}`, tool_input: tool_input as Json });
  const pub = (extra: Record<string, unknown> = {}) => ({ slug: "slug-1", files: [{ as: "index.html", path: page }], ...extra });
  const siteBase = { slug: "slug-1", path: page, sha: sha(html) };
  const sites: [string, string | null, number, string, string][] = [
    ["guide", tpl(siteBase), 60_000, siteEv("guide", {}), html],
    ["lookup", tpl(siteBase), 60_000, siteEv("get_artifact", { slug: "slug-1" }), html],
    ["lookup other", tpl(siteBase), 60_000, siteEv("list_files", { slug: "slug-2" }), html],
    ["publish", tpl(siteBase), 60_000, siteEv("publish_files", pub()), html],
    ["publish mode patch", tpl({ ...siteBase, uses: 1 }), 60_000, siteEv("publish_files", pub({ mode: "patch" })), html],
    ["third publish", tpl({ ...siteBase, uses: 2 }), 60_000, siteEv("publish_files", pub()), html],
    ["uses '1' (JS +)", tpl({ ...siteBase, uses: "1" }), 60_000, siteEv("publish_files", pub()), html],
    ["stale", tpl(siteBase), 16 * 60_000, siteEv("publish_files", pub()), html],
    ["other slug", tpl(siteBase), 60_000, siteEv("publish_files", pub({ slug: "slug-2" })), html],
    ["two files", tpl(siteBase), 60_000, siteEv("publish_files", { slug: "slug-1", files: [{ as: "index.html", path: page }, { as: "a.css", path: page }] }), html],
    ["other path", tpl(siteBase), 60_000, siteEv("publish_files", { slug: "slug-1", files: [{ as: "index.html", path: "/etc/hosts" }] }), html],
    ["title", tpl(siteBase), 60_000, siteEv("publish_files", pub({ title: "x" })), html],
    ["mode replace", tpl(siteBase), 60_000, siteEv("publish_files", pub({ mode: "replace" })), html],
    ["changed page", tpl(siteBase), 60_000, siteEv("publish_files", pub()), "<html>changed</html>"],
    ["other tool", tpl(siteBase), 60_000, siteEv("publish_version", pub()), html],
    ["no file", null, 0, siteEv("guide", {}), html],
    ["file null", "null", 0, siteEv("guide", {}), html],
    ["event null", tpl(siteBase), 60_000, "null", html],
  ];
  for (const [name, file, ageMs, stdin, pageText] of sites) {
    fs.writeFileSync(page, pageText);
    fs.rmSync(siteFile, { force: true });
    if (file !== null) fs.writeFileSync(siteFile, file.replace("__CREATED__", String(realNow() - ageMs)), { mode: 0o600 });
    const r = run(guardCommand(HOOKS.site, [siteFile]), stdin);
    const after = fs.existsSync(siteFile) ? v.normalizeArgv([fs.readFileSync(siteFile, "utf8").replace(/"createdAt":-?\d+/, '"createdAt":"<createdAt>"')])[0] : null;
    const norm = (x: string | null) => (x === null ? null : v.normalizeArgv([x])[0]);
    v.add("guards-hooks", "site", { name, file: norm(file), ageMs, stdin: norm(stdin), page: pageText }, { ...r, after });
  }
  fs.rmSync(siteFile, { force: true });
  fs.rmSync(path.dirname(page), { recursive: true, force: true });

  // ---------------------------------------------------------------- site-result (PostToolUse: never blocks)
  const resultFile = path.join(v.stateDir, "site-publish-result.json");
  for (const [name, stdin] of [
    ["response", ev({ tool_response: { version: "v2", ok: true } })],
    ["no response", ev({ tool_name: "x" })],
    ["null response", ev({ tool_response: null })],
    ["event null", "null"],
    ["garbage", "garbage"],
  ] as [string, string][]) {
    fs.rmSync(resultFile, { force: true });
    const r = run(nodeScript(HOOKS.siteResult, [resultFile]), stdin);
    const written = fs.existsSync(resultFile) ? fs.readFileSync(resultFile, "utf8").replace(/^\{"at":\d+/, '{"at":"<at>"') : null;
    v.add("guards-hooks", "siteResult", { name, stdin }, { ...r, written });
  }
  fs.rmSync(resultFile, { force: true });

  // ---------------------------------------------------------------- review-bash-guard
  for (const [name, stdin] of [
    ["git log", ev({ tool_name: "Bash", tool_input: { command: "git log -1" } })],
    ["rm", ev({ tool_name: "Bash", tool_input: { command: "rm -rf /" } })],
    ["pipe", ev({ tool_name: "Bash", tool_input: { command: "git log | grep -n x | head -3" } })],
    ["other tool", ev({ tool_name: "Read", tool_input: { file_path: "/etc/passwd" } })],
    ["no command", ev({ tool_name: "Bash" })],
    ["tool_input null", ev({ tool_name: "Bash", tool_input: null })],
    ["command a number", ev({ tool_name: "Bash", tool_input: { command: 5 } })],
    ["event null", "null"],
    ["garbage", "garbage"],
  ] as [string, string][]) {
    v.add("guards-hooks", "reviewBash", { name, stdin }, run(guardCommand(HOOKS.reviewBash), stdin));
  }
};
