import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import assert from "node:assert/strict";

process.env.SLACKME_TEST_STATE_DIR = fs.mkdtempSync(path.join(os.tmpdir(), "acs-activity-"));
const { activity, ACTIVITY_FILE } = await import("../src/activity.ts");

test("activity: one JSON line per event, private file, long text capped", () => {
  activity({ kind: "post", channel: "C1", threadTs: "1.1", ts: "1.2", text: "안녕", status: "sent" });
  activity({ kind: "answer", channel: "D1", ts: "2.1", status: "skipped", note: "off_topic" });
  activity({ kind: "post", channel: "C1", threadTs: "1.1", text: "x".repeat(5000), status: "sent" });
  const lines = fs.readFileSync(ACTIVITY_FILE, "utf8").trim().split("\n").map((l) => JSON.parse(l));
  assert.equal(lines.length, 3);
  assert.equal(lines[0].kind, "post");
  assert.equal(lines[0].text, "안녕");
  assert.ok(!Number.isNaN(Date.parse(lines[0].t)));
  assert.equal(lines[1].text, undefined, "a skipped message carries no text");
  assert.equal(lines[2].text.length, 4000);
  assert.equal(fs.statSync(ACTIVITY_FILE).mode & 0o777, 0o600);
});

test("activity: a top-level post's empty threadTs is stored as absent", () => {
  fs.rmSync(ACTIVITY_FILE, { force: true });
  activity({ kind: "post", channel: "D1", threadTs: "", ts: "", text: "hi", status: "sent" });
  const e = JSON.parse(fs.readFileSync(ACTIVITY_FILE, "utf8").trim());
  assert.equal("threadTs" in e, false);
  assert.equal("ts" in e, false);
});

test("activity: rotates past the size cap instead of growing forever", () => {
  fs.writeFileSync(ACTIVITY_FILE, "y".repeat(4 * 1024 * 1024 + 10));
  activity({ kind: "review", repo: "example-org/x", number: 1, status: "queued" });
  assert.ok(fs.existsSync(path.join(path.dirname(ACTIVITY_FILE), "activity.1.jsonl")));
  const lines = fs.readFileSync(ACTIVITY_FILE, "utf8").trim().split("\n");
  assert.equal(lines.length, 1);
  assert.equal(JSON.parse(lines[0]).status, "queued");
});
