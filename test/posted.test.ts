import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";

// Own state folder: the registry file lives in STATE_DIR.
process.env.SLACKME_TEST_STATE_DIR = fs.mkdtempSync(path.join(os.tmpdir(), "acs-posted-"));
const { fingerprint, hasLegacyMarker, isOwnPost, rememberPost } = await import("../src/posted.ts");
const { ownerAnsweredAfter, triggerReason } = await import("../src/trigger.ts");

// A fresh Slack-like ts per call (two calls in one millisecond must not collide).
let tick = 0;
const now = () => (Date.now() / 1000 + tick++ * 0.001).toFixed(6);

test("fingerprint: letters and digits only, survives links, mentions, emoji, markup and the old prefix", () => {
  assert.equal(fingerprint(":robot_face: *#7 봤는데* 이슈 <https://example.com/pr/7|PR> 3개 <@U0FAKEUSER1> :white_check_mark:"), "7봤는데이슈pr3개");
  assert.equal(fingerprint("> 🤖 넵 확인해볼게요"), "넵확인해볼게요");
  assert.equal(fingerprint("넵 `확인`해볼게요!"), "넵확인해볼게요");
});

test("legacy marker: posts from before the marker was dropped are still recognised by text", () => {
  assert.ok(hasLegacyMarker(":robot_face: x"));
  assert.ok(hasLegacyMarker("> :robot_face: *[ambient-cs 자동응답]*"));
  assert.ok(hasLegacyMarker("🤖 안녕"));
  assert.ok(!hasLegacyMarker("넵 확인해볼게요"));
});

test("isOwnPost: by recorded ts, by fingerprint in the same channel, short texts only near the post time", () => {
  const ts1 = now();
  rememberPost("C1", ts1, "#7 봤는데 실질적인 이슈 3개 있어요\n1) 같은 주문이 두 번 저장됨");
  assert.ok(isOwnPost({ text: "아무 글", ts: ts1, channel: "C1" }), "recorded ts");
  assert.ok(isOwnPost({ text: "#7 봤는데 실질적인 이슈 3개 있어요 1) 같은 주문이 두 번 저장됨", ts: now(), channel: "C1" }), "same text retyped, other ts");
  assert.ok(!isOwnPost({ text: "#7 봤는데 실질적인 이슈 3개 있어요 1) 같은 주문이 두 번 저장됨", ts: now(), channel: "C2" }), "other channel");

  rememberPost("D1", undefined, "넵 확인해볼게요");
  assert.ok(isOwnPost({ text: "넵 확인해볼게요", ts: now(), channel: "D1" }), "short ack, no ts, minutes later");
  const longAgo = ((Date.now() - 3 * 24 * 3600_000) / 1000).toFixed(6);
  assert.ok(!isOwnPost({ text: "넵 확인해볼게요", ts: longAgo, channel: "D1" }), "his own identical short line days apart is his");
  assert.ok(!isOwnPost({ text: "아니요 회의는 다음 주에 하는 게 좋겠어요", ts: now(), channel: "D1" }), "his real reply");
});

test("loop guard without the marker: our unmarked post never triggers, and our ack is not 'the owner answered'", () => {
  const ack = now();
  rememberPost("D9", ack, "넵 확인해볼게요");
  const q = { ts: (Number(ack) - 5).toFixed(6), user: "U0FAKECOLL1", text: "이번 주 배포 일정 공유해 주실 수 있나요", channel: "D9" };
  assert.equal(ownerAnsweredAfter([q, { ts: ack, user: "U0FAKEOWNER", text: "넵 확인해볼게요", channel: "D9" }], q.ts, "U0FAKEOWNER"), false, "the bot's ack");
  assert.equal(
    ownerAnsweredAfter([q, { ts: (Number(ack) + 40).toFixed(6), user: "U0FAKEOWNER", text: "넵 오늘 오후에 정리해서 올릴게요", channel: "D9" }], q.ts, "U0FAKEOWNER"),
    true,
    "his own reply",
  );

  const post = now();
  rememberPost("CX", post, "제가 ✅ 누르면 GitHub에 라인 코멘트로 올라가요 <@U0FAKEOWNER>");
  const P = { channels: ["CX"], approverUserId: "U0FAKEOWNER", botUserId: "U0FAKEBOT1", questionChannels: [], allowDMs: true };
  assert.equal(
    triggerReason({ channel: "CX", user: "U0FAKEOWNER", text: "제가 ✅ 누르면 GitHub에 라인 코멘트로 올라가요 <@U0FAKEOWNER>", ts: post }, P),
    null,
    "an unmarked bot post that mentions him does not re-trigger",
  );
  assert.equal(triggerReason({ channel: "CX", user: "U0FAKEOWNER", text: "<@U0FAKEOWNER> 이거 봐줘", ts: now() }, P), "mention", "his real self-mention still does");
});

test("review fixes: author-aware, time-limited text match, and a send that returned no ts", () => {
  // A send that landed on Slack but returned no ts: recorded before the send, by text only.
  rememberPost("C7", undefined, "#7 봤는데 문제없어 보여요 GitHub에서 승인 드렸습니다");
  assert.ok(isOwnPost({ text: "#7 봤는데 문제없어 보여요 GitHub에서 승인 드렸습니다", ts: now(), channel: "C7", user: "U0FAKEOWNER" }, "U0FAKEOWNER"), "no ts, text matches");
  assert.ok(
    !isOwnPost({ text: "#7 봤는데 문제없어 보여요 GitHub에서 승인 드렸습니다", ts: now(), channel: "C7", user: "U0FAKECOLL2" }, "U0FAKEOWNER"),
    "a colleague quoting it is not us: the bot only posts from his account",
  );
  const eightDaysOn = ((Date.now() + 8 * 24 * 3600_000) / 1000).toFixed(6);
  assert.ok(!isOwnPost({ text: "#7 봤는데 문제없어 보여요 GitHub에서 승인 드렸습니다", ts: eightDaysOn, channel: "C7", user: "U0FAKEOWNER" }, "U0FAKEOWNER"), "same words a week later are his");
});

test("shared installs: a marked post is ours only from our own account, but no bot's post is ever answered", async () => {
  const { isBotPost } = await import("../src/posted.ts");
  const owner = "U0FAKEOWNER";
  assert.ok(isOwnPost({ text: ":robot_face: 넵", user: owner }, owner), "our marked post");
  assert.ok(isOwnPost({ text: ":robot_face: 넵" }, owner), "author unknown: the old rule");
  assert.ok(!isOwnPost({ text: ":robot_face: 넵 확인해볼게요", user: "U0FAKECOLL1" }, owner), "a colleague's bot is not us");
  assert.ok(isBotPost({ text: ":robot_face: 넵 확인해볼게요", user: "U0FAKECOLL1" }, owner), "…but still a bot");
  assert.ok(!isBotPost({ text: "회의록 올렸어요", user: "U0FAKECOLL1" }, owner), "a person");
});
