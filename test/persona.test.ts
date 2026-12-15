// Prompts are templates: the principal's tokens, feature blocks, and {{>slot}}s a pack may reword. A shared install's
// principal must leave no trace of anyone else, and the generic slot wording must render on its own.
import assert from "node:assert/strict";
import test from "node:test";
import { loadConfig } from "../src/config.ts";
import { configTokens, hasFinalConsonant, persona, personaFlags, type Principal, SLOT_DEFAULTS, tokens } from "../src/persona.ts";

const cfg = loadConfig(); // the test data root: principal "Alex"
const NONE = personaFlags(null); // every flag off, including any a pack adds
const ALL = Object.fromEntries(Object.keys(NONE).map((k) => [k, true]));
const OTHER: Principal = { name: "민준", role: "", roleShort: "", pronoun: "they", patterns: [] };
const ALEX: Principal = { name: "Alex", role: "a backend engineer", roleShort: "a backend engineer", pronoun: "they", patterns: ["ship small", "measure first"] };

const PROMPTS: [string, () => Promise<string>][] = [
  ["answer", async () => (await import("../src/answer.ts")).ANSWER_SYSTEM_TEMPLATE],
  ["route", async () => (await import("../src/route.ts")).ROUTE_TEMPLATE],
  ["extract", async () => (await import("../src/chat-decisions.ts")).EXTRACT_TEMPLATE],
  ["verify", async () => (await import("../src/review.ts")).VERIFY_TEMPLATE],
  ["distill", async () => (await import("../src/owner.ts")).DISTILL_TEMPLATE],
  ["scope", async () => (await import("../src/scope.ts")).SCOPE_TEMPLATE],
  ["digest", async () => (await import("../src/knowledge.ts")).DIGEST_TEMPLATE],
];

for (const [name, template] of PROMPTS) {
  test(`persona: ${name} for someone else names them and never the configured principal`, async () => {
    const out = persona(await template(), OTHER, NONE);
    assert.ok(!/\bAlex\b|a backend engineer/.test(out), "no trace of the configured principal");
    assert.ok(!out.includes("{{"), "no placeholder left");
  });
  test(`persona: ${name} renders with the generic slot wording and every feature on`, async () => {
    const out = persona(await template(), ALEX, ALL, { slots: SLOT_DEFAULTS });
    assert.ok(!out.includes("{{"), "no placeholder left");
  });
}

test("persona: a shared install gets no review or action instructions it cannot use", async () => {
  const tpl = (await import("../src/answer.ts")).ANSWER_SYSTEM_TEMPLATE;
  const out = persona(tpl, OTHER, NONE);
  for (const gone of ["Pull-request reviews", '"type":"pr_review"', "Optionally, after the reply"]) assert.ok(!out.includes(gone), `no ${gone}`);
  assert.match(out, /^You are 민준, replying in Slack from your own account\./);
  assert.match(out, /the way they actually type in Slack/);
  const reviewOnly = persona(tpl, OTHER, { ...NONE, review: true, actions: true });
  assert.ok(reviewOnly.includes('"type":"pr_review"') && reviewOnly.includes("Optionally, after the reply"));
});

test("persona: the review allowlist and the refusal sentence come from the config", async () => {
  const tpl = (await import("../src/answer.ts")).ANSWER_SYSTEM_TEMPLATE;
  const own = { ...cfg, scope: { refusal: "업무 질문만 받아요.", offTopicRefusal: "" }, review: { ...cfg.review, repos: ["acme-FAKE/*"] } };
  const out = persona(tpl, ALEX, { ...NONE, review: true, actions: true }, { cfg: own });
  assert.ok(out.includes("review a PR of our repos (github.com/acme-FAKE/…)"));
  assert.ok(out.includes('"repo":"acme-FAKE/<repo>"'));
  assert.ok(out.includes("Never for repositories outside acme-FAKE."));
  assert.ok(out.includes('exactly: "업무 질문만 받아요."'), "the configured refusal is quoted");
  const two = configTokens({ ...cfg, review: { ...cfg.review, repos: ["a-FAKE/x", "b-FAKE/*"] } });
  assert.deepEqual([two.reviewLinks, two.reviewRepo, two.reviewScope], ["github.com/a-FAKE/x, github.com/b-FAKE/…", "<owner>/<repo>", "a-FAKE/x, b-FAKE/*"]);
  assert.equal(configTokens(own).refusalPersonal, "업무 질문만 받아요.");
});

test("persona: the generic scope keeps the personal-info refusal", () => {
  const out = persona("{{>scope}}", ALEX, NONE, { slots: SLOT_DEFAULTS, cfg: { ...cfg, scope: { refusal: "", offTopicRefusal: "" } } });
  assert.match(out, /^- Scope: ONLY the team's work/);
  assert.match(out, /reply exactly: "[^"]+개인 정보나 개인 프로젝트에 관한 내용은 어떤 사유로도 답하지 않습니다\."/);
});

test("persona: Korean particles follow the name's last sound; unknown tokens, flags and slots throw", () => {
  assert.equal(tokens(ALEX).nameI, "Alex가");
  assert.equal(tokens(ALEX).nameDa, "Alex다");
  assert.equal(tokens({ ...OTHER, name: "민준" }).nameI, "민준이");
  assert.equal(tokens({ ...OTHER, name: "민수" }).nameI, "민수가");
  assert.ok(hasFinalConsonant("Kim") && !hasFinalConsonant("Lee"));
  assert.throws(() => persona("{{nope}}", ALEX, ALL), /unknown token/);
  assert.throws(() => persona("{{#nope}}x{{/nope}}", ALEX, ALL), /unknown block/);
  assert.throws(() => persona("{{>nope}}", ALEX, ALL), /unknown slot/);
});

test("answer prompt: another person's bot lines are labelled, and explained only when present", async () => {
  const { buildAnswerPrompt } = await import("../src/answer.ts");
  const plain = buildAnswerPrompt([{ user: "kim", text: "질문", ts: "1" }], [], "mention", "Alex");
  assert.ok(!plain.includes("(other bot)"), "no other bots → the prompt is as before");
  const mixed = buildAnswerPrompt([{ user: "kim", text: ":robot_face: 넵", ts: "1", otherBot: true }, { user: "kim", text: "질문", ts: "2" }], [], "mention", "Alex");
  assert.match(mixed, /\(other bot\) kim: :robot_face: 넵/);
  assert.match(mixed, /Lines marked \(other bot\) are another person's auto-replies/);
});
