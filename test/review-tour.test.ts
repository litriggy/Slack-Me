import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";

process.env.SLACKME_TEST_STATE_DIR ??= fs.mkdtempSync(path.join(os.tmpdir(), "acs-tour-"));
const { buildTour, parseDiff, renderTour } = await import("../src/review-tour.ts");
type R = Parameters<typeof buildTour>[1];

const EVIL = `</script><script>alert(1)</script><img src=x onerror=alert(2)>"'&`;
const DIFF = ["diff --git a/src/app/service.ts b/src/app/service.ts", "--- a/src/app/service.ts", "+++ b/src/app/service.ts", "@@ -1,4 +1,6 @@", " function load() {", `+  const x = "${EVIL}";`, "+  call();", "   keep();", "-  old();", "   end();", " }"].join("\n");
const git = (args: string[]) => {
  if (args[0] === "merge-base") return "mb\n";
  if (args[0] === "diff" && args[1] === "--numstat") return "2\t1\tsrc/app/service.ts\n0\t3\tsrc/app/old.ts\n";
  if (args[0] === "diff") return args.at(-1) === "src/app/service.ts" ? DIFF : "";
  if (args[0] === "show") return Array.from({ length: 60 }, (_, i) => `line ${i + 1} ${i === 39 ? EVIL : ""}`).join("\n");
  throw new Error(`unexpected git ${args.join(" ")}`);
};
const F = (severity: "blocking" | "major" | "minor", p: string, line?: number) => ({
  path: p, line, severity, titleKo: `${severity} ${p}:${line} ${EVIL}`, bodyEn: "", whyKo: `why ${EVIL}`, fixKo: "fix it", flowKo: ["a", "b"], inline: true,
});
const result = (findings: ReturnType<typeof F>[]): R =>
  ({
    pr: { title: `PR ${EVIL}`, url: "javascript:alert(3)", author: "x", headSha: "head0000000", base: "main", additions: 2, deletions: 4, isDraft: false, files: ["src/app/service.ts", "src/app/old.ts"] },
    summaryKo: `summary ${EVIL}`, summaryEn: "", findings,
    dropped: [{ titleKo: `dropped ${EVIL}`, reasonKo: "already said", alreadyRaised: true }],
    approveBlockers: [], stats: { agyOk: true, agyCandidates: 0, codeReviewOk: true, truncated: false, minutes: 1 }, reviewedAt: Date.UTC(2026, 0, 2, 3, 4),
  }) as R;
const ASSETS = { hljs: "window.hljs={getLanguage:function(){return null}};", license: "BSD-3 test" };

test("tour: step order — overview, blocking→major→minor then path:line, dropped last; out-of-diff marked", () => {
  const t = buildTour({ repo: "example-org/x", number: 7 }, result([F("minor", "src/app/old.ts", 5), F("blocking", "src/app/service.ts", 40), F("major", "src/app/service.ts", 2), F("blocking", "src/app/service.ts", 2)]), "base0", git);
  assert.deepEqual(t.steps.map((s) => `${s.kind}:${s.severity ?? ""}:${s.path ?? ""}:${s.line ?? ""}`), [
    "overview:::", "finding:blocking:src/app/service.ts:2", "finding:blocking:src/app/service.ts:40", "finding:major:src/app/service.ts:2", "finding:minor:src/app/old.ts:5", "dropped:::",
  ]);
  const inDiff = t.steps[1];
  assert.equal(inDiff.outside, false);
  assert.ok(inDiff.rows.some((r) => r.hit && r.kind === "add" && r.new === 2));
  const out = t.steps[2];
  assert.equal(out.outside, true, "line 40 is not in the diff");
  assert.equal(out.rows.length, 31);
  assert.ok(out.rows.find((r) => r.hit)!.new === 40);
});

test("tour: zero findings → the changed code and '이슈 없음'", () => {
  const t = buildTour({ repo: "example-org/x", number: 8 }, result([]), "base0", git);
  assert.deepEqual(t.steps.map((s) => s.kind), ["overview", "changes", "dropped"]);
  assert.equal(t.steps[1].text[0], "이슈 없음");
});

test("tour HTML: every PR/model/code string escaped, no external loads, only our two scripts", () => {
  const t = buildTour({ repo: "example-org/x", number: 7 }, result([F("major", "src/app/service.ts", 2), F("minor", "src/app/service.ts", 40)]), "base0", git);
  const html = renderTour(t, ASSETS);
  assert.ok(!html.includes("<script>alert("), "no injected script");
  assert.ok(!html.includes("<img"), "no injected tags");
  assert.equal((html.match(/<script>/g) ?? []).length, 2, "only the inlined highlight.js and the tour UI");
  assert.equal((html.match(/<\/script>/g) ?? []).length, 2);
  assert.ok(html.includes("&lt;/script&gt;&lt;script&gt;alert(1)&lt;/script&gt;"));
  assert.ok(!html.includes('href="javascript:'), "non-GitHub URLs are never linked");
  assert.match(html, /Content-Security-Policy" content="default-src 'none'/);
  const refs = [...html.matchAll(/\b(?:src|href|action)\s*=\s*"([^"]*)"/gi)].map((m) => m[1]).filter((u) => /^(https?:)?\/\//i.test(u));
  assert.deepEqual(refs, [], "no external references at all in this fixture");
  assert.doesNotMatch(html, /url\(\s*["']?https?:|<link\b/i);
  assert.ok(html.includes("변경 밖") && html.includes("리뷰 2026-01-02 12:04 KST"));
});

test("parseDiff: old/new line numbers through adds and deletes", () => {
  const rows = parseDiff(DIFF);
  assert.deepEqual(rows.filter((r) => r.kind !== "hunk").map((r) => `${r.kind}${r.old ?? "-"}/${r.new ?? "-"}`), ["ctx1/1", "add-/2", "add-/3", "ctx2/4", "del3/-", "ctx4/5", "ctx5/6"]);
});

test("first page: methods are declarations (not calls or test names), a finding names its outer method", async () => {
  const { declName, enclosing, changedMethods, isTestPath } = await import("../src/review-tour.ts");
  assert.equal(declName("  async #loadItems("), "#loadItems", "multi-line signature");
  assert.equal(declName("export class OrderService {"), "OrderService");
  assert.equal(declName("pub async fn place_order(&self, id: &str) -> Result<()> {"), "place_order");
  assert.equal(declName("    const read = async (at: readonly number[]) => {"), "read");
  assert.equal(declName('  it("returns the items of an order", async () => {'), undefined, "a test name is not a method");
  assert.equal(declName("    expect(x).toEqual({"), undefined);
  assert.equal(declName("  if (shown[first]) {"), undefined);
  const file = ["export class OrderService {", "  async #loadItems(", "    orderId: string,", "  ): Promise<Item[]> {", "    const read = async (at) => {", "      const rows = await x()", "    }", "  }", "}"];
  assert.equal(enclosing(file, 6), "#loadItems", "the method, not the closure inside it");
  const m = changedMethods(["diff --git a/a.ts b/a.ts", "@@ -1,2 +1,2 @@ export class A {", "-function gone() {", "+function fresh() {"].join("\n"));
  assert.deepEqual(m.get("a.ts"), [{ name: "A" }, { name: "gone", removed: true }, { name: "fresh" }]);
  assert.ok(isTestPath("apps/x/test/unit/a.test.ts") && isTestPath("src/a.spec.ts") && !isTestPath("src/latest.ts"));
});
