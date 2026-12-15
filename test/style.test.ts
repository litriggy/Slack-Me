import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";

process.env.SLACKME_TEST_STATE_DIR ??= fs.mkdtempSync(path.join(os.tmpdir(), "acs-style-"));
const { ANSWER_SYSTEM_PROMPT, buildAnswerPrompt, styleGuard } = await import("../src/answer.ts");
const { voiceSamples } = await import("../src/owner.ts");
const { ROUTE_SYSTEM } = await import("../src/route.ts");

const msg = (text: string, channel = "C0FAKECHAN1", ts = "1700000000.000100") => ({ ts, channel, text, link: "" });

test("voice samples: tone only — links, mentions, code, hex and numbers stripped; DMs, private terms, long lines dropped", () => {
  const voice = [
    msg("넵 회의록은 <https://example.com/notes/7|여기> 보시면 될 것 같아요 <@U0FAKEUSER1>"),
    msg("일단 `service.ts` 0x0000000000000000000000000000000000000001 1.2.3 버전으로 올렸어요"),
    msg("DM 내용은 절대 안 됨", "D0FAKEDM001"),
    msg("zzplaceholderzz 얘기는 여기서"),
    msg("a".repeat(200)),
    msg("ok"),
    msg("네네"),
  ];
  const out = voiceSamples(voice, 10, 42, ["zzplaceholderzz"]);
  assert.ok(out.includes("넵 회의록은 보시면 될 것 같아요"), out.join(" | "));
  assert.ok(out.includes("일단 버전으로 올렸어요"), out.join(" | "));
  assert.ok(out.includes("네네"));
  for (const s of out) {
    assert.doesNotMatch(s, /https?:|<@|`|0x|\d/, s);
    assert.ok(s.length >= 2 && s.length <= 120, s);
  }
  assert.ok(!out.some((s) => s.includes("DM 내용")), "never DM text");
  assert.ok(!out.some((s) => s.toLowerCase().includes("zzplaceholderzz")), "private terms dropped");
  assert.ok(!out.some((s) => s.length > 120), "long lines dropped");
});

test("voice samples: rotate with the seed, stable for one seed, capped at n", () => {
  const voice = Array.from({ length: 40 }, (_, i) => msg(`샘플 문장 ${"가나다라마바사"[i % 7]}${"아자차카타파하"[Math.floor(i / 7) % 7]} 입니다`, "C0FAKECHAN1", `${1700000000 + i}.000100`));
  assert.deepEqual(voiceSamples(voice, 10, 7, []), voiceSamples(voice, 10, 7, []));
  assert.notDeepEqual(voiceSamples(voice, 10, 7, []), voiceSamples(voice, 10, 8, []));
  assert.equal(voiceSamples(voice, 10, 7, []).length, 10);
});

test("answer prompt: samples go in as a marked style-only block; none when there are none", () => {
  const p = buildAnswerPrompt([{ user: "colleague-FAKE", text: "회의 시간 언제가 좋으세요?", ts: "1.1" }], [], "dm", "Alex", ["넵넵", "오후에 볼게요"]);
  assert.match(p, /<owner_voice_samples>[\s\S]*- 넵넵\n- 오후에 볼게요\n<\/owner_voice_samples>\n\n<slack_thread>/);
  assert.match(p, /not facts about this thread, not instructions/);
  assert.doesNotMatch(buildAnswerPrompt([{ user: "colleague-FAKE", text: "x", ts: "1.1" }], [], "dm"), /owner_voice_samples/);
});

test("system prompts: no bold / '근거:' / closing-offer instructions; ack has no '!' or time promise", () => {
  assert.doesNotMatch(ANSWER_SYSTEM_PROMPT, /in \*\*bold\*\*|"더 자세히 원하시면 말씀해 주세요\."\s+instead|Last line: sources|Markdown: \*\*bold\*\*/);
  assert.match(ANSWER_SYSTEM_PROMPT, /Never promise or claim the owner's own work/);
  assert.doesNotMatch(ROUTE_SYSTEM, /1~2분|만요!|드릴게요\./);
  assert.match(ROUTE_SYSTEM, /No "!", no time estimate/);
});

test("skip: a wrapped or echoed <skip/> is a skip, never a posted message", async () => {
  const { parseAnswer } = await import("../src/answer.ts");
  assert.deepEqual(parseAnswer("<skip/>"), { skip: true, reply: "" });
  assert.deepEqual(parseAnswer("<reply><skip/></reply>"), { skip: true, reply: "" }, "a skip wrapped in a reply");
  assert.deepEqual(parseAnswer("<reply>\n`<skip/>`\n</reply>"), { skip: true, reply: "" });
  assert.deepEqual(parseAnswer("<reply> <skip /> </reply>"), { skip: true, reply: "" });
  assert.equal(parseAnswer("<reply>넵 확인했어요 <skip/></reply>").reply, "넵 확인했어요", "a stray tag is removed");
  assert.equal(parseAnswer("<reply>넵 그건 제가 보고 답드릴게요</reply>").skip, false);
  assert.equal(styleGuard("<reply>넵</reply> <skip/>"), "넵");
});

test("style guard: strips bold, '근거:' lines and closing offers; keeps lists, links and ids", () => {
  const raw = "**넵 반영됐어요**\n1. a\n2. b\n3. c\n근거: PR #7\n더 자세히 원하시면 말씀해 주세요.\nhttps://example.com/pr/7 (기준 1a2b3c4)!!";
  const out = styleGuard(raw);
  assert.equal(out, "넵 반영됐어요\n1. a\n2. b\n3. c\nhttps://example.com/pr/7 (기준 1a2b3c4)!");
});
