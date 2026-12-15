import assert from "node:assert/strict";
import { test } from "node:test";
import { wantsAck } from "../src/core.ts";

const OWNER = "U0FAKEOWNER";
const bot = { user: "Alex", text: "넵 회의록 정리해서 올려둘게요", ts: "1700000000.000100", isBot: true };
const ask = { user: "colleague-FAKE-1", text: "그럼 오늘 안에 공유 부탁드려요", ts: "1700000060.000100" };
const base = { reason: "followup" as const, requester: "U0FAKECOLL1", messageTs: ask.ts };

test("ack: explicit calls always get the 'on it' line", () => {
  for (const reason of ["mention", "bot-mention", "dm"] as const) assert.equal(wantsAck({ ...base, reason, thread: [ask] }, OWNER), true, reason);
});

test("ack: an untagged followup replying straight to the bot gets it", () => {
  assert.equal(wantsAck({ ...base, thread: [bot, ask] }, OWNER), true);
  assert.equal(wantsAck({ ...base, thread: [ask, bot] }, OWNER), true, "thread order does not matter");
});

test("ack: no ack when the followup does not reply to the bot, comes from the owner, or is passive", () => {
  const other = { user: "colleague-FAKE-2", text: "저도 궁금해요", ts: "1700000030.000100" };
  assert.equal(wantsAck({ ...base, thread: [bot, other, ask] }, OWNER), false, "someone else spoke in between");
  assert.equal(wantsAck({ ...base, requester: OWNER, thread: [bot, ask] }, OWNER), false, "owner's own line");
  assert.equal(wantsAck({ ...base, thread: [ask] }, OWNER), false, "nothing before it");
  for (const reason of ["thread", "question"] as const) assert.equal(wantsAck({ ...base, reason, thread: [bot, ask] }, OWNER), false, reason);
});
