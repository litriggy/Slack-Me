// Agent C (core) parity vectors: the pure functions of answer.ts, core.ts, scope.ts, route.ts and signal.ts.
// Public run only: parseAnswer must see NO pack (every non-pr_review action is refused with the core's text), and none
// of these functions depend on the principal. Inputs use invented ids only (…FAKE…, example-org/example-repo).
import type { Json, ParityContext } from "../export-parity.ts";

const J = (x: unknown): Json => JSON.parse(JSON.stringify(x ?? null)) as Json;

export default async (v: ParityContext): Promise<void> => {
  if (v.mode !== "public") return;
  const A = await import("../../src/answer.ts");
  const C = await import("../../src/core.ts");
  const S = await import("../../src/scope.ts");
  const R = await import("../../src/route.ts");
  const G = await import("../../src/signal.ts");

  // ---- parseAnswer: the tag step, the pr_review schema (zod texts), the core's refusal of pack-less actions
  const pr = (fields: Record<string, unknown>) => `<reply>넵 시작할게요</reply>\n<action>${JSON.stringify({ type: "pr_review", ...fields })}</action>`;
  const repo = "example-org/example-repo";
  const raws: string[] = [
    "<skip/>",
    "<skip />",
    "<SKIP/>",
    "<reply>보내드릴게요</reply>",
    "<reply><skip/></reply>",
    "<reply>\n`<skip/>`\n</reply>",
    "<reply> <skip /> </reply>",
    "<reply>넵 확인했어요 <skip/></reply>",
    "<reply>넵 그건 제가 보고 답드릴게요</reply>",
    "no tags at all, just text",
    "",
    "   \n  ",
    "<reply></reply>",
    "<reply>a</reply> and <reply>b</reply>",
    "<reply>unclosed",
    "<reply>**굵게** 답해요</reply>",
    "<reply>`'\"*_~.</reply>",
    "<reply>...</reply>",
    "hello <action>{\"type\":\"raw_call_FAKE\"}</action> world",
    "<skip/> but <reply>still a reply</reply>",
    "<reply>x</reply><action>{\"type\":\"raw_call_FAKE\",\"to\":\"0x0000000000000000000000000000000000000001\",\"data\":\"0x\"}</action>",
    "<reply>x</reply><action>{not json</action>",
    "<reply>x</reply><action>   </action>",
    "<reply>x</reply><action>3</action>",
    "<reply>x</reply><action>null</action>",
    "<reply>x</reply><action>[1]</action>",
    "<reply>x</reply><action>\"pr_review\"</action>",
    "<reply>x</reply><action>true</action>",
    "<reply>x</reply><action>{\"n\":1}</action>",
    "<reply>x</reply><action>{\"type\":5}</action>",
    "<reply>x</reply><action>{\"type\":\"fake_ping\",\"n\":3}</action><action>{\"type\":\"fake_ping\",\"n\":-1}</action>",
    `<reply></reply><action>${JSON.stringify({ type: "pr_review", repo, number: 7 })}</action>`,
    `<skip/><action>${JSON.stringify({ type: "pr_review", repo, number: 7 })}</action>`,
    pr({ repo, number: "7" }),
    pr({ repo, number: 7 }),
    pr({ repo, number: 7.5 }),
    pr({ repo, number: 0 }),
    pr({ repo, number: -1 }),
    pr({ repo, number: -1.5 }),
    pr({ repo, number: "abc" }),
    pr({ repo, number: "" }),
    pr({ repo, number: " 8 " }),
    pr({ repo, number: "0x10" }),
    pr({ repo, number: "1e3" }),
    pr({ repo, number: null }),
    pr({ repo, number: true }),
    pr({ repo, number: false }),
    pr({ repo, number: [7] }),
    pr({ repo, number: [1, 2] }),
    pr({ repo, number: {} }),
    pr({ repo }),
    pr({ repo, number: 1e20 }),
    pr({ repo, number: -1e20 }),
    pr({ repo, number: -0 }),
    pr({ repo, number: 9007199254740993 }),
    `<reply>x</reply><action>{"type":"pr_review","repo":"${repo}","number":1e999}</action>`,
    `<reply>x</reply><action>{"type":"pr_review","repo":"${repo}","number":-1e999}</action>`,
    pr({ repo, number: "Infinity" }),
    pr({ number: 7 }),
    pr({ repo: 5, number: 7 }),
    pr({ repo: null, number: 7 }),
    pr({ repo: ["a/b"], number: 7 }),
    pr({ repo: "https://github.com/a/b", number: 1 }),
    pr({ repo: "a/b/c", number: 1 }),
    pr({ repo: "a b/c", number: 1 }),
    pr({ repo: "a/b", number: 1 }),
    pr({ repo: "https://github.com/a/b", number: "abc" }),
    pr({ repo: 5, number: -2.5 }),
    pr({ repo, number: 7, rerun: true }),
    pr({ repo, number: 7, rerun: "true" }),
    pr({ repo, number: 7, rerun: "yes" }),
    pr({ repo, number: 7, rerun: false }),
    pr({ repo, number: 7, rerun: 1 }),
    pr({ repo, number: 7, rerun: null }),
    pr({ repo, number: 7, extra: "kept out" }),
    `${pr({ repo, number: 7 })}<action>${JSON.stringify({ type: "pr_review", repo, number: 8, rerun: true })}</action>`,
    `${pr({ repo: "bad", number: 7 })}<action>${JSON.stringify({ type: "pr_review", repo, number: 8 })}</action>`,
    `${pr({ repo, number: 7 })}<action>{"type":"raw_call_FAKE"}</action><action>{oops</action>`,
    `<reply>many</reply>${Array.from({ length: 11 }, (_, i) => `<action>{"type":"fake_ping","n":${i + 1}}</action>`).join("")}`,
    `<reply>many</reply>${Array.from({ length: 12 }, (_, i) => `<action>${JSON.stringify({ type: "pr_review", repo, number: i + 1 })}</action>`).join("")}`,
    "<reply>a</reply>\n<action>\n  {\"type\":\"pr_review\",\"repo\":\"example-org/example-repo\",\"number\":3}\n</action>\n",
    "<reply>  multi\nline\r\nreply  </reply>",
  ];
  for (const raw of raws) v.add("core-answer", "parseAnswer", { raw }, v.attempt(() => J(A.parseAnswer(raw))));
  v.add("core-answer", "MAX_ACTIONS", {}, A.MAX_ACTIONS);

  // ---- styleGuard, toMrkdwn, and the reply body as Core.respond builds it (core.ts:231-232)
  const styles = [
    "**넵 반영됐어요**\n1. a\n2. b\n3. c\n근거: PR #7\n더 자세히 원하시면 말씀해 주세요.\nhttps://example.com/pr/7 (기준 1a2b3c4)!!",
    "<reply>넵</reply> <skip/>",
    "<REPLY>x</REPLY> < skip / > <Action>y</Action>",
    "**a** and **b**",
    "**multi\nline**",
    "  근거 : 문서\nok",
    "근거:x",
    "궁금한 점 있으면 말씀해 주세요\n궁금한 거 있으시면\n궁금한 게 있으면\n궁금한 것 있으면",
    "더 자세히 보고 싶으면",
    "wow!!!\n\n\n\nnext!!",
    "a\r\n\r\n\r\nb",
    "  \n trailing spaces \n  ",
    "",
    "***triple***",
    "!! start",
  ];
  for (const s of styles) v.add("core-answer", "styleGuard", { s }, A.styleGuard(s));
  const mrk = [
    "## Title\n**b** [x](https://a.b)",
    "# h1\n###### h6\n####### h7",
    "#nospace",
    "#\n\nabc",
    "  # indented",
    "[x](ftp://a) [y](http://b) [z](https://c/d?e=f)",
    "[a](https://b) [c](https://d)",
    "**a**b**",
    "**x** **y**",
    "[nested [x]](https://a)",
    "plain",
  ];
  for (const s of mrk) v.add("core-answer", "toMrkdwn", { s }, A.toMrkdwn(s));
  const bodies = [
    "넵 확인했어요\n기준: repo@1a2b3c4",
    "넵\n  _*기준: repo@abc*_\n끝",
    "기준: x\n기준: y",
    "**넵**\n\n\n\n기준: x\n",
    "## 제목\n[링크](https://example.com)",
    "x 기준: y",
  ];
  for (const reply of bodies) {
    const body = A.styleGuard(reply.replace(/^\s*_?\*?기준:.*$/gm, "")).trimEnd();
    v.add("core-answer", "replyBody", { reply }, { markdown: body, mrkdwn: A.toMrkdwn(body) });
  }

  // ---- core.ts: toMarkdown, the out() text (redact without secrets), stripMentions, wantsAck
  const md = [
    "*bold*",
    "a *b* c",
    "(*b*)",
    ">*quote*",
    "*a*.",
    "*a*,b",
    "*a*b*",
    "_it_",
    "a _b_ c",
    "_a_b",
    "x_y_z",
    "multi\n*line*\n_x_",
    "**already**",
    "`code` *b*:",
    "*한글 굵게* 다음",
    "* not bold *",
  ];
  for (const s of md) v.add("core-answer", "toMarkdown", { s }, C.toMarkdown(s));
  const slackToken = ["xoxb", "FAKE0123456789", "abc"].join("-");
  for (const s of ["*a* and token " + slackToken, "plain", ["xapp", "1", "FAKE0123456789"].join("-") + " *x*"]) {
    v.add("core-answer", "outMarkdown", { s }, A.redact(C.toMarkdown(s)));
  }
  const mentions = [
    "<@U0FAKEUSER1|Alex> <https://x/pull/7|pull/7> 다시 돌려",
    "<@U0FAKE1> hi <@U0FAKE2|B>",
    "<@u0fake> lower stays",
    "  <@U0FAKE1>  ",
    "<@U0FAKE1|> empty label",
    "<#C0FAKECHAN1|general> channel ref stays",
  ];
  for (const s of mentions) v.add("core-answer", "stripMentions", { s }, C.stripMentions(s));

  const OWNER = "U0FAKEOWNER";
  const bot = { user: "Alex", text: "넵 정리해서 올려둘게요", ts: "1700000000.000100", isBot: true };
  const ask = { user: "colleague-FAKE-1", text: "오늘 안에 공유 부탁드려요", ts: "1700000060.000100" };
  const other = { user: "colleague-FAKE-2", text: "저도요", ts: "1700000030.000100" };
  const later = { user: "Alex", text: "나중 줄", ts: "1700000090.000100", isBot: true };
  const tie = { user: "colleague-FAKE-3", text: "같은 시각", ts: "1700000000.0001", isBot: false };
  const acks: [string, string, unknown[]][] = [
    ["mention", "U0FAKECOLL1", [ask]],
    ["bot-mention", "U0FAKECOLL1", []],
    ["dm", OWNER, [ask]],
    ["followup", "U0FAKECOLL1", [bot, ask]],
    ["followup", "U0FAKECOLL1", [ask, bot]],
    ["followup", "U0FAKECOLL1", [bot, other, ask]],
    ["followup", OWNER, [bot, ask]],
    ["followup", "U0FAKECOLL1", [ask]],
    ["followup", "U0FAKECOLL1", [ask, later]],
    ["followup", "U0FAKECOLL1", [bot, tie, ask]],
    ["followup", "U0FAKECOLL1", [tie, bot, ask]],
    ["thread", "U0FAKECOLL1", [bot, ask]],
    ["question", "U0FAKECOLL1", [bot, ask]],
  ];
  for (const [reason, requester, thread] of acks) {
    const input = { reason, requester, messageTs: ask.ts, thread };
    v.add("core-answer", "wantsAck", { ...input, ownerId: OWNER } as Json, C.wantsAck(input as never, OWNER));
  }

  // ---- scope + router parsing
  const verdicts = ["in_scope", "personal", "off_topic", "in_scope but also personal", "I think yes", "", "  IN_SCOPE \n", "in_scope.", "in_scopex", "Off_Topic", "not personal", "personally", "in_scope\npersonal", "verdict: in_scope", "in_scope off_topic"];
  for (const raw of verdicts) v.add("core-gates", "parseVerdict", { raw }, S.parseVerdict(raw));
  const routes = [
    '{"route":"quick","ack":"넵, 바로 볼게요!"}',
    'sure: {"route":"deep","ack":"  코드 보고   정리할게요 "}',
    "nonsense",
    "{}",
    '{"route":"quick"}',
    '{"route":"QUICK","ack":5}',
    '{"route":"quick","ack":null}',
    '{"ack":[1,2]}',
    '{"ack":{"a":1}}',
    '{"ack":true}',
    'x { "route": "quick", "ack": "a" } y }',
    "}{",
    "{",
    "}",
    "",
    `{"route":"quick","ack":"${"가".repeat(130)}"}`,
    '{"route":"quick","ack":"a\\n\\tb\\u00a0c\\u3000d"}',
    '```json\n{"route":"quick","ack":"넵 바로 할게요"}\n```',
  ];
  for (const raw of routes) v.add("core-gates", "parseRoute", { raw }, J(R.parseRoute(raw)));

  // ---- signal body (ids and timestamps only)
  const bodies2 = [
    '{"channel":"C0FAKECHAN1","ts":"1700000200.000100","thread_ts":"1700000100.000100","user":"U0FAKEUSER1"}',
    '{"channel":"C0FAKECHAN1"}',
    '{"channel":"evil; rm","ts":"x","text":"hello"}',
    "not json",
    "",
    "{}",
    "5",
    "[1]",
    '"str"',
    '{"channel":"D0FAKEDM001","ts":"1700000200.000100"}',
    '{"channel":"G0FAKEGRP01","user":"W0FAKEUSER"}',
    '{"channel":"C123","user":"U123"}',
    '{"channel":"c0fakechan1"}',
    '{"channel":"C0FAKECHAN1","ts":"170000020.000100"}',
    '{"channel":"C0FAKECHAN1","ts":"17000002000.1"}',
    '{"channel":"C0FAKECHAN1","ts":"170000020000.1"}',
    '{"channel":"C0FAKECHAN1","ts":"1700000200.0001000"}',
    '{"channel":"C0FAKECHAN1","ts":"1700000200"}',
    '{"channel":5,"ts":1700000200.0001}',
    '{"channel":"C0FAKECHAN1\\n"}',
  ];
  for (const body of bodies2) v.add("core-signal", "parseSignal", { body }, v.attempt(() => J(G.parseSignal(body))));
  // TS throws on a JSON null body (a TypeError after the 204: it would crash the bot); Swift returns {} (listed).
  v.add("core-signal", "parseSignal", { body: "null" }, v.attempt(() => J(G.parseSignal("null"))));
};
