import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { test } from "node:test";
import { Approvals, stableKey, utcDay } from "../src/approvals.ts";
import { containsPrivateTerm, parseAnswer, redact, toMrkdwn } from "../src/answer.ts";
import { parseVerdict } from "../src/scope.ts";
import { buildClaudeArgs } from "../src/claude.ts";
import { loadConfig } from "../src/config.ts";
import { appendEntries, compact, parseEntries } from "../src/knowledge.ts";
import { looksLikeQuestion, ownerAnsweredAfter, triggerReason } from "../src/trigger.ts";

const OWNER = "U0FAKEOWNER";
const P = { channels: ["C0FAKECHANX", "C0FAKECHANQ"], approverUserId: OWNER, botUserId: "U0FAKEBOT1", questionChannels: ["C0FAKECHANQ"], allowDMs: false };
const msg = (o: Partial<Parameters<typeof triggerReason>[0]>) => ({ channel: "C0FAKECHANX", user: "U0FAKECOLL1", text: "", ts: "1.1", ...o });

test("owner already answered: a later line of his own counts; bot replies, earlier lines and others don't", () => {
  const q = { ts: "1700000100.000100", user: "U0FAKECOLL1", text: "다음 주 배포 일정 공유 부탁드려요" };
  const his = (ts: string, text: string) => ({ ts, user: OWNER, text });
  assert.equal(ownerAnsweredAfter([q, his("1700000200.000100", "넵넵")], q.ts, OWNER), true, "he replied after");
  assert.equal(ownerAnsweredAfter([his("1700000000.000100", "일정 정리 중이에요"), q], q.ts, OWNER), false, "his line before the question");
  assert.equal(ownerAnsweredAfter([q, his("1700000200.000100", ":robot_face: 넵 확인해볼게요")], q.ts, OWNER), false, "the bot's own ack");
  assert.equal(ownerAnsweredAfter([q, { ts: "1700000200.000100", user: "U0FAKECOLL2", text: "저도요" }], q.ts, OWNER), false, "someone else");
  assert.equal(ownerAnsweredAfter([{ ...q, user: OWNER, text: `<@${OWNER}> 이거 답해줘` }], q.ts, OWNER), false, "the message itself");
  assert.equal(ownerAnsweredAfter([q, his("1700000199.9", "목요일로 할게요")], q.ts, OWNER), true, "ts compared as numbers");
});

test("trigger: mention of approver, bot mention, question channel", () => {
  assert.equal(triggerReason(msg({ text: `<@${OWNER}> 이거 봐줘` }), P), "mention");
  assert.equal(triggerReason(msg({ text: `<@${OWNER}|Alex> 이거 봐줘` }), P), "mention", "MCP labelled form");
  assert.equal(triggerReason(msg({ text: `<@${OWNER}X> 다른 사람` }), P), null);
  assert.equal(triggerReason(msg({ text: "<@U0FAKEBOT1> 질문" }), P), "bot-mention");
  assert.equal(triggerReason(msg({ channel: "C0FAKECHANQ", text: "staging 주소가 뭐예요?" }), P), "question");
  assert.equal(triggerReason(msg({ channel: "C0FAKECHANQ", text: "배포 끝났습니다" }), P), null);
  assert.equal(triggerReason(msg({ channel: "C0FAKECHANX", text: "staging 주소가 뭐예요?" }), P), null);
});

test("trigger: ignores bots, self, approver, edits, DMs, thread replies for question mode", () => {
  assert.equal(triggerReason(msg({ botId: "B1", text: `<@${OWNER}>` }), P), null);
  assert.equal(triggerReason(msg({ user: "U0FAKEBOT1", text: `<@${OWNER}>` }), P), null);
  assert.equal(triggerReason(msg({ user: OWNER, text: `<@${OWNER}|Alex> 이거 해 주세요` }), P), "mention", "owner self-mention invokes the bot");
  assert.equal(triggerReason(msg({ user: OWNER, text: "그냥 메모" }), P), null, "owner's ordinary message");
  assert.equal(triggerReason(msg({ user: OWNER, text: `:robot_face: **[ambient-cs 자동응답]**\n<@${OWNER}> 승인해 주세요` }), P), null, "bot reply never re-triggers");
  assert.equal(triggerReason(msg({ text: `:robot_face: echo <@${OWNER}>` }), P), null, "bot-prefixed text from anyone");
  assert.equal(triggerReason(msg({ user: OWNER, text: "<@U0FAKEBOT1> 알려줘" }), P), "bot-mention");
  assert.equal(triggerReason(msg({ subtype: "message_changed", text: `<@${OWNER}>` }), P), null);
  assert.equal(triggerReason(msg({ channelType: "im", text: `<@${OWNER}>` }), P), null);
  assert.equal(triggerReason(msg({ channel: "C0FAKECHANQ", text: "왜 그래요?", ts: "2.2", threadTs: "1.1" }), P), null);
});

test("trigger: channels outside the allowlist are ignored, even direct mentions", () => {
  assert.equal(triggerReason(msg({ channel: "C0FAKEOTHR1", text: `<@${OWNER}> 급해요` }), P), null);
  assert.equal(triggerReason(msg({ channel: "C0FAKEOTHR1", text: "<@U0FAKEBOT1> 질문" }), P), null);
});

test("trigger: 1:1 DMs to the approver (when enabled); never group DMs, own DMs or trivia", () => {
  const D = { ...P, allowDMs: true };
  assert.equal(triggerReason(msg({ channel: "D0FAKEDM001", text: "staging 주소 알려줘" }), D), "dm");
  assert.equal(triggerReason(msg({ channel: "D0FAKEDM001", text: "staging 주소 알려줘" }), P), null, "off unless enabled");
  assert.equal(triggerReason(msg({ channel: "D0FAKEDM001", user: OWNER, text: "메모" }), D), null, "own DM");
  assert.equal(triggerReason(msg({ channel: "D0FAKEDM001", text: "ㅇ" }), D), null, "trivial");
  assert.equal(triggerReason(msg({ channel: "G0FAKEMPIM1", channelType: "mpim", text: "질문?" }), D), null, "group DM");
  assert.equal(triggerReason(msg({ channel: "D0FAKEDM001", botId: "B1", text: "알림" }), D), null, "bot DM");
});

test("trigger: replies in a thread the bot is part of continue the conversation", () => {
  const T = { ...P, activeThreads: new Set(["C0FAKECHANX:100.1"]) };
  assert.equal(triggerReason(msg({ text: "0x0000000000000000000000000000000000000001 10개요", ts: "100.5", threadTs: "100.1" }), T), "followup");
  assert.equal(triggerReason(msg({ text: "0x00… 10개요", ts: "100.5", threadTs: "999.9" }), T), null, "unrelated thread");
  assert.equal(triggerReason(msg({ user: OWNER, text: "메모", ts: "100.6", threadTs: "100.1" }), T), null, "owner still needs a self-mention");
  assert.equal(triggerReason(msg({ text: ":robot_face: echo", ts: "100.7", threadTs: "100.1" }), T), null, "bot reply");
  assert.equal(triggerReason(msg({ channel: "C0FAKEOTHR1", text: "x", ts: "100.5", threadTs: "100.1" }), { ...T, activeThreads: new Set(["C0FAKEOTHR1:100.1"]) }), null, "allowlist still applies");
});

test("threadReason: untagged replies in the owner's threads", async () => {
  const { threadReason } = await import("../src/trigger.ts");
  const base = { authorIsOwner: false, text: "이거 어느 브랜치예요?", ownerInThread: false, botActiveInThread: false, previousIsBot: false };
  assert.equal(threadReason({ ...base, ownerInThread: true }), "thread", "colleague in owner's thread");
  assert.equal(threadReason(base), null, "colleague in a thread without the owner");
  assert.equal(threadReason({ ...base, authorIsOwner: true, botActiveInThread: true, previousIsBot: true, text: "0x00…, 1개" }), "followup", "owner answering the bot");
  assert.equal(threadReason({ ...base, authorIsOwner: true, botActiveInThread: true, previousIsBot: false }), null, "owner talking to colleagues");
  assert.equal(threadReason({ ...base, authorIsOwner: true, ownerInThread: true }), null, "owner never triggers via ownerInThread");
  assert.equal(threadReason({ ...base, ownerInThread: true, text: ":robot_face: x" }), null, "bot reply");
});

test("bot replies are recognised however the Slack MCP renders them (loop guard)", async () => {
  const { isBotReply } = await import("../src/trigger.ts");
  const { unquote, threadTsFromLink } = await import("../src/mcpfetch.ts");
  assert.ok(isBotReply(`> :robot_face: *[ambient-cs 자동응답]*\n> :lock: 승인 요청 <@${OWNER}>`), "blockquoted");
  assert.ok(isBotReply("🤖 *[ambient-cs 자동응답]* 안녕"), "emoji rendered");
  assert.ok(isBotReply(":robot_face: x"));
  assert.ok(!isBotReply("링크도 공유해줘봐"));
  // the bot's own approval prompt (owner account, @mentions the owner) must never trigger
  const prompt = `> :robot_face: *[ambient-cs 자동응답]*\n> :lock: *실행 승인 요청* \`#a1b2c3d4\`\n> <@${OWNER}|Alex> 이 메시지에 :white_check_mark: 를 달면 실행`;
  assert.equal(triggerReason(msg({ user: OWNER, text: prompt, ts: "5.5", threadTs: "1.1" }), P), null);
  assert.equal(unquote("> a\n>\n> b"), "a\n\nb");
  assert.equal(unquote("a\n> b"), "a\n> b", "only undo a full blockquote");
  assert.equal(threadTsFromLink("https://x/archives/C0FAKECHAN1/p1700000200000100?thread_ts=1700000100.000100&cid=C0FAKECHAN1", "1700000200.000100"), "1700000100.000100");
  assert.equal(threadTsFromLink("https://x/archives/C0FAKECHAN1/p1700000100000100", "1700000100.000100"), undefined);
});

test("owner memory learns only from the owner's own channel messages", async () => {
  const { ownerVoiceEligible } = await import("../src/owner.ts");
  assert.ok(ownerVoiceEligible({ user: OWNER, channel: "C0FAKECHAN1", text: "회의는 목요일 오후가 좋을 것 같아요" }, OWNER));
  assert.ok(!ownerVoiceEligible({ user: OWNER, channel: "D0FAKEDM001", text: "DM 내용" }, OWNER), "DM");
  assert.ok(!ownerVoiceEligible({ user: OWNER, channel: "C0FAKECHAN1", text: ":robot_face: **결론**" }, OWNER), "bot reply");
  assert.ok(!ownerVoiceEligible({ user: OWNER, channel: "C0FAKECHAN1", text: `<@${OWNER}|Alex> 이거 해줘` }, OWNER), "command to the bot");
  assert.ok(!ownerVoiceEligible({ user: "U0FAKECOLL2", channel: "C0FAKECHAN1", text: "x" }, OWNER), "someone else");
});

test("signal body: only ids and timestamps get through", async () => {
  const { parseSignal } = await import("../src/signal.ts");
  assert.deepEqual(parseSignal('{"channel":"C0FAKECHAN1","ts":"1700000200.000100","thread_ts":"1700000100.000100","user":"U0FAKEUSER1"}'),
    { channel: "C0FAKECHAN1", ts: "1700000200.000100", threadTs: "1700000100.000100", user: "U0FAKEUSER1" });
  assert.deepEqual(parseSignal('{"channel":"C0FAKECHAN1"}'), { channel: "C0FAKECHAN1", ts: undefined, threadTs: undefined, user: undefined });
  assert.deepEqual(parseSignal('{"channel":"evil; rm","ts":"x","text":"hello"}'), { channel: undefined, ts: undefined, threadTs: undefined, user: undefined });
  assert.deepEqual(parseSignal("not json"), {});
});

test("looksLikeQuestion", () => {
  assert.ok(looksLikeQuestion("배포 승인 어떻게 해요"));
  assert.ok(looksLikeQuestion("is this right?"));
  assert.ok(!looksLikeQuestion("ㅇㅋ"));
  assert.ok(!looksLikeQuestion("배포 완료했습니다."));
});

test("parseAnswer: reply, skip, and action types no pack handles are refused", () => {
  assert.deepEqual(parseAnswer("<skip/>"), { skip: true, reply: "" });
  assert.deepEqual(parseAnswer("<reply>보내드릴게요</reply>"), { skip: false, reply: "보내드릴게요" });
  const evil = parseAnswer('<reply>x</reply><action>{"type":"raw_call_FAKE","to":"0x0000000000000000000000000000000000000001","data":"0x"}</action>');
  assert.equal(evil.intent, undefined, "unknown action types are refused");
  assert.match(evil.intentError ?? "", /^type: /);
  assert.match(parseAnswer("<reply>x</reply><action>{not json</action>").intentError ?? "", /action JSON 파싱 실패/);
});

test("approvals: single execution claim, expiry, reject, daily total", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "acs-"));
  const ap = new Approvals(60_000, "a.json", dir);
  const intent = { type: "fake_ping", n: 1 };
  const a = ap.create({ intent, summary: "ping 1", amount: "1 FAKE", channel: "C", threadTs: "1", requestMsgTs: "1", approvalMsgTs: "2", requester: "U" });
  assert.equal(ap.byApprovalMsg("C", "2")?.id, a.id);
  assert.equal(ap.get(a.id)?.summary, "ping 1", "display-ready summary kept with the record");
  assert.equal(ap.get(a.id)?.amount, "1 FAKE");
  assert.equal(ap.get(a.id)?.expiresAt, ap.get(a.id)!.createdAt + 60_000, "the deadline the app counts down to");
  const first = ap.claimForExecution(a.id);
  assert.ok(first && first !== "expired");
  assert.equal(ap.claimForExecution(a.id), null, "duplicate reaction cannot execute twice");
  const b = ap.create({ intent, channel: "C", threadTs: "1", requestMsgTs: "1", approvalMsgTs: "3", requester: "U" });
  assert.equal(ap.claimForExecution(b.id, Date.now() + 120_000), "expired");
  const c = ap.create({ intent, channel: "C", threadTs: "1", requestMsgTs: "1", approvalMsgTs: "4", requester: "U" });
  assert.ok(ap.reject(c.id));
  assert.equal(ap.claimForExecution(c.id), null);
  ap.addSpent("2026-01-02", 5n);
  ap.addSpent("2026-01-02", 7n);
  assert.equal(ap.spentToday("2026-01-02"), 12n);
  assert.equal(utcDay(Date.UTC(2026, 0, 2, 23, 59)), "2026-01-02");
});

test("approvals: equal actions in a thread are found whatever the key order", () => {
  const ap = new Approvals(60_000, "a.json", fs.mkdtempSync(path.join(os.tmpdir(), "acs-")));
  const a = ap.create({ intent: { type: "fake_ping", n: 1, to: "x" }, channel: "C", threadTs: "1.1", requestMsgTs: "1.2", approvalMsgTs: "", requester: "U" });
  ap.claimForExecution(a.id);
  ap.finish(a.id, "done", "r");
  assert.equal(ap.recentSame({ to: "x", n: 1, type: "fake_ping" }, "1.1")?.id, a.id);
  assert.equal(ap.recentSame({ to: "y", n: 1, type: "fake_ping" }, "1.1"), undefined);
  assert.equal(stableKey({ b: [1, { d: 1, c: 2 }], a: 1 }), '{"a":1,"b":[1,{"c":2,"d":1}]}');
});

test("redact + mrkdwn", () => {
  const slackToken = ["xoxb", "123456789012", "abc"].join("-");
  assert.equal(redact(`tok ${slackToken} and key 0123456789abcdef01234567`, ["0x0123456789abcdef01234567"]), "tok [redacted] and key [redacted]");
  assert.equal(toMrkdwn("## Title\n**b** [x](https://a.b)"), "*Title*\n*b* <https://a.b|x>");
});

test("claude args: read-only tools, no MCP, secrets denied", () => {
  const args = buildClaudeArgs({ systemPrompt: "s", model: "sonnet", timeoutSec: 1, tools: ["Read", "Grep", "Glob"] });
  assert.ok(args.includes("--strict-mcp-config"));
  assert.ok(args.includes("dontAsk"));
  const dis = args.slice(args.indexOf("--disallowedTools") + 1);
  for (const t of ["Bash", "Write", "Edit", "WebFetch"]) assert.ok(dis.includes(t));
  assert.ok(args.join(" ").includes("Read(./.env)"));
  const allowed = args.slice(args.indexOf("--allowedTools") + 1);
  assert.ok(allowed.includes("Read(./repos/**)"));
  assert.ok(!allowed.includes("Read"), "unscoped Read would allow any absolute path");
  assert.equal(args[args.indexOf("--mcp-config") + 1], '{"mcpServers":{}}');
});

test("claude args: pack servers come only from a pack's config block (none here)", () => {
  const cfg = loadConfig();
  const args = buildClaudeArgs({ systemPrompt: "s", model: "sonnet", timeoutSec: 1, tools: ["Read"], packTools: true }, cfg);
  assert.deepEqual(JSON.parse(args[args.indexOf("--mcp-config") + 1]), { mcpServers: {} }, "no server without a configured block");
  const allowed = args.slice(args.indexOf("--allowedTools") + 1);
  assert.ok(!allowed.some((t) => t.startsWith("Bash") || t === "Read"), "still no shell, no unscoped read");
});

test("scope: verdict parsing fails closed; private terms block output", () => {
  assert.equal(parseVerdict("in_scope"), "in_scope");
  assert.equal(parseVerdict("personal"), "personal");
  assert.equal(parseVerdict("in_scope but also personal"), "personal");
  assert.equal(parseVerdict("I think yes"), "off_topic");
  assert.equal(parseVerdict(""), "off_topic");
  assert.equal(containsPrivateTerm("연락처는 Someone@Example.com 입니다", ["someone@example.com"]), "someone@example.com");
  assert.equal(containsPrivateTerm("배포 승인 방법", ["someone@example.com", "ab"]), null);
});

test("knowledge: parse, dedupe by link, compaction to archive", () => {
  const e = parseEntries('blah [{"kind":"결정","summary":"주간 회의는 목요일","ts":"1.2"},{"kind":"잡담","summary":"x","ts":"1.3"}]');
  assert.equal(e.length, 1);
  let doc = "# H\n";
  doc = appendEntries(doc, "2026-01-01", ["- [결정] a — u · #c · https://x/p1"]);
  doc = appendEntries(doc, "2026-01-01", ["- [결정] a again — u · #c · https://x/p1", "- [사실] b — u · #c · https://x/p2"]);
  assert.equal(doc.match(/https:\/\/x\/p1/g)?.length, 1);
  assert.equal(doc.match(/## 2026-01-01/g)?.length, 1);
  doc = appendEntries(doc, "2026-01-02", ["- [할일] c — u · #c · https://x/p3"]);
  const archived: string[] = [];
  const small = compact(doc, 60, (m, t) => archived.push(`${m}:${t}`));
  assert.ok(!small.includes("## 2026-01-01"));
  assert.ok(small.includes("## 2026-01-02"));
  assert.ok(archived[0].startsWith("2026-01:## 2026-01-01"));
});

test("send-guard: only exact outbox text, allowlisted channel, in-thread", async () => {
  const { enqueue } = await import("../src/outbox.ts");
  // Exactly the command Claude Code runs (hookcmd.ts): quoted absolute paths, fail closed.
  const { guardCommand, HOOKS, runHook } = await import("../src/hookcmd.ts");
  const cfg = loadConfig(); // the test data root: the hook reads the same file
  const ch = cfg.trigger.channels[0];
  assert.ok(ch && cfg.trigger.dms, "the test config allowlists a channel and DMs");
  const run = (input: object) => runHook(guardCommand(HOOKS.send), input);
  const send = (o: object) => ({ tool_name: "mcp__claude_ai_Slack__slack_send_message", tool_input: o });
  const text = `guard-test ${Date.now()}`;
  enqueue(ch, "111.222", text);
  assert.equal(run(send({ channel_id: ch, thread_ts: "111.222", message: text + " (edited)" })), 2, "altered text");
  assert.equal(run(send({ channel_id: "C0FAKEOTHR1", thread_ts: "111.222", message: text })), 2, "other channel");
  assert.equal(run(send({ channel_id: ch, message: text })), 2, "not in thread");
  assert.equal(run(send({ channel_id: "U0FAKEUSER1", thread_ts: "111.222", message: text })), 2, "a user id is not a DM");
  assert.equal(run(send({ channel_id: ch, thread_ts: "111.222", message: text })), 0, "exact match passes");
  assert.equal(run(send({ channel_id: ch, thread_ts: "111.222", message: text })), 2, "single use");
  assert.equal(run({ tool_name: "mcp__claude_ai_Slack__slack_add_reaction", tool_input: {} }), 2, "other write tools");
  // DMs (config trigger.dms = true): top-level reply allowed, still exact-match + single use
  const dmText = `dm-guard-test ${Date.now()}`;
  enqueue("D0FAKEDM123", "", dmText);
  assert.equal(run(send({ channel_id: "D0FAKEDM123", message: dmText + "!" })), 2, "DM altered text");
  assert.equal(run(send({ channel_id: "D0FAKEDM123", message: dmText })), 0, "DM exact top-level passes");
  assert.equal(run(send({ channel_id: "D0FAKEDM123", message: dmText })), 2, "DM single use");
  assert.equal(run({ tool_name: "mcp__claude_ai_Slack__slack_read_thread", tool_input: {} }), 0, "reads pass");
});

test("poster: message link → ts", async () => {
  const { linkToTs } = await import("../src/poster.ts");
  assert.equal(linkToTs("https://example.slack.com/archives/C0FAKECHAN1/p1700000000000100?thread_ts=1"), "1700000000.000100");
  assert.equal(linkToTs("https://example.slack.com/archives/D0FAKEDM001/p1700000000000200"), "1700000000.000200", "DM link");
  assert.equal(linkToTs("https://x/archives/C0FAKECHAN1/p1700000000000100", "1700000000.000100"), undefined, "never the thread parent");
});

test("connector env: strips auth overrides and secrets so the Slack connector stays available", async () => {
  const { connectorEnv } = await import("../src/connector-env.ts");
  process.env.CLAUDE_CODE_OAUTH_TOKEN = "t"; process.env.SLACK_BOT_TOKEN = "x"; process.env.PRIVATE_TERMS = "p";
  const e = connectorEnv({ SEND_GUARD_VERIFY: "1" });
  assert.equal(e.CLAUDE_CODE_OAUTH_TOKEN, undefined);
  assert.equal(e.SLACK_BOT_TOKEN, undefined);
  assert.equal(e.PRIVATE_TERMS, undefined);
  assert.equal(e.SEND_GUARD_VERIFY, "1");
  assert.ok(e.PATH);
});
