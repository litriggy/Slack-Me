/**
 * Channel decision log vectors (agent D) → knowledge-digest.jsonl, from the real knowledge.ts in the scratch tree:
 *   parseEntries, formatEntry, appendEntries, compact   the pure parts
 *   digest      digestMessages end to end: each run's prompt / system prompt / model, decisions.md, archive/, the count
 *   digestOnce  the CLI's digest over a fake SlackIO: cursors (state/knowledge-cursor.json) and what it digested
 */
import fs from "node:fs";
import path from "node:path";
import type { Json, ParityContext } from "../export-parity.ts";
import { fixedDate, Restore, result, Stubs, textCall, textOrNull, treeJson, withTerms } from "./knowledge-harness.ts";

type Item = { ts: string; author: string; text: string; link: string; replyTo?: string };

export default async (v: ParityContext): Promise<void> => {
  if (v.mode !== "public") return;
  const K = await import("../../src/knowledge.ts");
  const { KNOWLEDGE_DIR, loadConfig } = await import("../../src/config.ts");
  const F = "knowledge-digest";
  const decisions = path.join(KNOWLEDGE_DIR, "decisions.md");
  const archive = path.join(KNOWLEDGE_DIR, "archive");
  const cursorFile = path.join(v.stateDir, "knowledge-cursor.json");
  const postedFile = path.join(v.stateDir, "posted.jsonl");
  const restore = new Restore();
  restore.save(decisions, archive, cursorFile, postedFile);
  fs.rmSync(postedFile, { force: true });
  const stubs = new Stubs();
  stubs.claude();
  try {
    // ---------------------------------------------------------------- parseEntries
    const raws = [
      'blah [{"kind":"결정","summary":"주간 회의는 목요일","ts":"1.2"},{"kind":"잡담","summary":"x","ts":"1.3"}]',
      "[]",
      "NONE",
      "[not json]",
      '{"kind":"결정","summary":"객체 하나","ts":"1.2"}',
      '설명 [{"kind":"사실","summary":"abc","ts":"1700000000.000100","extra":1}] 그리고 [1] 끝',
      '[{"kind":"할일","summary":"ab","ts":"1.2"},{"kind":"변경","summary":"' + "가".repeat(400) + '","ts":"1.2"},{"kind":"변경","summary":"' + "가".repeat(401) + '","ts":"1.2"}]',
      '[{"kind":"결정","summary":"😀😀","ts":"1.2"},{"kind":"결정","summary":"' + "😀".repeat(200) + '","ts":"1.2"},{"kind":"결정","summary":"' + "😀".repeat(201) + '","ts":"1.2"}]',
      '[{"kind":"결정","summary":"점 없는 ts","ts":"17"},{"kind":"결정","summary":"점 두 개","ts":"1.2.3"},{"kind":"결정","summary":"숫자 ts","ts":1.2},{"kind":"결정","summary":"앞 공백 ts","ts":" 1.2"}]',
      '[null, 1, "x", [], {"kind":"결정"}, {"kind":"결정","summary":null,"ts":"1.2"}, {"kind":"결정 ","summary":"공백 종류","ts":"1.2"}]',
      '```json\n[{"kind":"결정","summary":"코드 블록 안","ts":"1.5"}]\n```',
      '[{"kind":"결정","summary":"첫 배열","ts":"1.5"}] 사이 글 [{"kind":"사실","summary":"둘째 배열","ts":"1.6"}]',
      '{"items": [{"kind":"결정","summary":"감싼 객체","ts":"1.5"}]}',
    ];
    for (const raw of raws) v.add(F, "parseEntries", { raw }, K.parseEntries(raw) as unknown as Json);

    // ---------------------------------------------------------------- formatEntry
    const fmts: [Json, string, string, string][] = [
      [{ kind: "결정", summary: "  주간 회의는\n목요일   오후 ", ts: "1.2" }, "Alex", "<#C0FAKECHAN1>", "https://example.slack.com/archives/C0FAKECHAN1/p1700000000000100"],
      [{ kind: "사실", summary: "탭\t과 공백", ts: "1.2" }, "", "#general", ""],
    ];
    for (const [e, author, ch, link] of fmts) v.add(F, "formatEntry", { entry: e, author, channelName: ch, link }, K.formatEntry(e as never, author, ch, link));

    // ---------------------------------------------------------------- appendEntries (sequences)
    const seqs: [string, [string, string[]][]][] = [
      [
        "# H\n",
        [
          ["2026-01-01", ["- [결정] a — u · #c · https://x/p1"]],
          ["2026-01-01", ["- [결정] a again — u · #c · https://x/p1", "- [사실] b — u · #c · https://x/p2"]],
          ["2026-01-02", ["- [할일] c — u · #c · https://x/p3", "- [할일] c dup in batch — u · #c · https://x/p3"]],
          ["2026-01-02", []],
          ["2026-01-03", ["no separator at all", "- [결정] trailing sep — u · #c · ", "- [결정] d — u · #c · https://x/p4"]],
        ],
      ],
      ["# no trailing newline", [["2026-02-01", ["- [결정] e — u · #c · https://x/p5"]]]],
      ["# H\n\n## 2026-03-01\n- [결정] f — u · #c · https://x/p6\n", [["2026-03-01", ["- [결정] g — u · #c · https://x/p7"]]]],
    ];
    for (const [doc0, steps] of seqs) {
      const docs: string[] = [];
      let doc = doc0;
      for (const [day, lines] of steps) docs.push((doc = K.appendEntries(doc, day, lines)));
      v.add(F, "appendEntries", { doc: doc0, steps }, docs);
    }

    // ---------------------------------------------------------------- compact
    const big = (day: string, n: number, filler = "가") => `## ${day}\n${Array.from({ length: n }, (_, i) => `- [결정] ${filler.repeat(10)} ${i} — u · #c · https://x/${day}/${i}`).join("\n")}\n`;
    const docs: [string, number][] = [
      ["# H\n\n" + big("2026-01-01", 3) + "\n" + big("2026-01-02", 3) + "\n" + big("2026-02-01", 3), 400],
      ["# H\n\n" + big("2026-01-01", 3) + big("2026-01-02", 3), 60],
      ["# H\n\n" + big("2026-01-01", 2), 10],
      ["# H\n\n" + big("2026-01-01", 2, "😀") + big("2026-01-02", 2, "a") + big("2026-01-03", 2, "é"), 500],
      ["# H\n" + big("2026-01-01", 2) + "## 2026-01-02 (heading with suffix)\n- x\n" + big("2026-01-03", 1), 200],
      ["# H\r\n## 2026-01-01\r\n- crlf\r\n## 2026-01-02\n- lf\n## 2026-01-03\n- z\n", 30],
      ["# H\n\n" + big("2026-01-01", 1), 100000],
    ];
    for (const [doc, maxBytes] of docs) {
      const archived: [string, string][] = [];
      const out = K.compact(doc, maxBytes, (m, t) => archived.push([m, t]));
      v.add(F, "compact", { doc, maxBytes }, { doc: out, archived });
    }

    // ---------------------------------------------------------------- digestMessages end to end
    const cfg = loadConfig();
    const link = (ts: string, ch = "C0FAKECHAN1") => `https://example.slack.com/archives/${ch}/p${ts.replace(".", "")}`;
    const it = (ts: string, author: string, text: string, replyTo?: string, ch?: string): Item => ({ ts, author, text, link: link(ts, ch), ...(replyTo ? { replyTo } : {}) });
    const reply = (entries: Json[]) => `다음과 같습니다.\n${JSON.stringify(entries)}`;
    type D = { name: string; items: Item[]; doc: string | null; maxKb: number; replies: string[]; terms: string[] };
    const longs = Array.from({ length: 28 }, (_, i) => it(`${1767000000 + i}.000100`, `작성자${i}`, `${"긴 메시지 ".repeat(260)}${i}`));
    const runs: D[] = [
      {
        name: "<#C0FAKECHAN1>",
        items: [
          it("1767000300.000100", "Kim", "배포는 목요일 오후로 확정했어요", "1767000100.000100"),
          it("1767000100.000100", "Lee", "배포 언제 하죠?"),
          it("1767000200.000100", "Alex", "  여러 줄\n\n공백   메시지  ", "1767000200.000100"),
          it("1767000400.000100", "Alex", ":robot_face: 봇이 쓴 글이라 빠져요"),
          it("1767000500.000100", "Park", "   "),
          it("1767000600.000100", "Choi", "zzinternal 이야기"),
        ],
        doc: null,
        maxKb: 48,
        replies: [
          reply([
            { kind: "결정", summary: "배포는 목요일 오후로 확정", ts: "1767000300.000100" },
            { kind: "사실", summary: "zzinternal 서버 주소", ts: "1767000600.000100" },
            { kind: "할일", summary: "모르는 ts 항목", ts: "1767999999.000100" },
            { kind: "잡담", summary: "형식 밖", ts: "1767000100.000100" },
          ]),
        ],
        terms: ["zzinternal"],
      },
      {
        name: "#general",
        items: longs,
        doc: `${K.appendEntries(K.appendEntries("# 기존 기록\n", "2025-12-01", ["- [결정] 예전 결정 — u · #c · https://x/old1"]), "2025-12-02", ["- [사실] 예전 사실 — u · #c · https://x/old2"])}`,
        maxKb: 1,
        replies: [reply([{ kind: "결정", summary: "첫 조각의 결정", ts: "1767000000.000100" }]), reply([{ kind: "변경", summary: "둘째 조각의 변경", ts: "1767000027.000100" }, { kind: "결정", summary: "같은 링크 중복", ts: "1767000000.000100" }])],
        terms: [],
      },
      { name: "<#C0FAKECHAN2>", items: [it("1767000700.000100", "Kim", "아무 결정 없음", undefined, "C0FAKECHAN2")], doc: "# 손으로 쓴 헤더만", maxKb: 48, replies: [result("[]")], terms: [] },
      { name: "<#C0FAKECHAN1>", items: [it("1767000800.000100", "Kim", ":robot_face: 전부 봇 글")], doc: null, maxKb: 48, replies: [], terms: [] },
    ];
    for (const r of runs) {
      fs.rmSync(decisions, { force: true });
      fs.rmSync(archive, { recursive: true, force: true });
      if (r.doc !== null) {
        fs.mkdirSync(KNOWLEDGE_DIR, { recursive: true });
        fs.writeFileSync(decisions, r.doc);
      }
      stubs.replies(
        "claude",
        r.replies.map((x) => (x.startsWith("{") ? x : result(x))),
      );
      const c = { ...cfg, knowledge: { ...cfg.knowledge, maxDecisionsKb: r.maxKb } };
      const added = await withTerms(r.terms, () => stubs.use(() => fixedDate(() => K.digestMessages(c, r.name, r.items))));
      const calls = stubs.take("claude").map(textCall);
      v.add(F, "digest", r as unknown as Json, { added, calls, doc: textOrNull(decisions), archive: treeJson(archive) });
    }

    // ---------------------------------------------------------------- digestOnce over a fake SlackIO
    type H = { ts: string; user: string; text?: string; thread_ts?: string; bot_id?: string; subtype?: string };
    const history: Record<string, H[]> = {
      C0FAKECHAN1: [
        { ts: "1767000100.000100", user: "U0FAKEKIM1", text: "릴리스는 금요일로 <@U0FAKELEE1>" },
        { ts: "1767000200.000100", user: "U0FAKELEE1", text: "봇 글", bot_id: "B0FAKE" },
        { ts: "1767000300.000100", user: "U0FAKELEE1", text: "입장", subtype: "channel_join" },
        { ts: "1767000400.000100", user: "U0FAKELEE1", text: "스레드에서 공유", subtype: "thread_broadcast", thread_ts: "1767000100.000100" },
        { ts: "1767000500.000100", user: "U0FAKELEE1", text: "  " },
        { ts: "1767000600.000100", user: "U0FAKEKIM1" },
      ],
    };
    const asked: Json[] = [];
    const io = {
      channelSince: async (channel: string, oldest: string) => {
        asked.push({ channel, oldest });
        return history[channel] ?? [];
      },
      userName: async (u: string) => `이름-${u}`,
      humanize: async (t: string) => t.replace(/<@(U[A-Z0-9]+)>/g, "@$1"),
      permalink: (channel: string, ts: string, thread?: string) => `https://example.slack.com/archives/${channel}/p${ts.replace(".", "")}${thread ? `?thread_ts=${thread}` : ""}`,
      channelName: async (c: string) => `#ch-${c}`,
    };
    for (const cursor of [null, { C0FAKECHAN1: "1767000000.000100", CZZZ: "9" }]) {
      fs.rmSync(decisions, { force: true });
      fs.rmSync(cursorFile, { force: true });
      if (cursor) fs.writeFileSync(cursorFile, JSON.stringify(cursor, null, 2));
      asked.length = 0;
      stubs.replies("claude", [result(JSON.stringify([{ kind: "결정", summary: "릴리스는 금요일", ts: "1767000100.000100" }]))]);
      const added = await stubs.use(() => fixedDate(() => K.digestOnce(cfg, io as never, 14)));
      const calls = stubs.take("claude").map(textCall);
      v.add(F, "digestOnce", { history: history as unknown as Json, cursor, channels: cfg.knowledge.channels }, { added, asked: [...asked], calls, doc: textOrNull(decisions), cursor: textOrNull(cursorFile) });
    }
  } finally {
    stubs.remove();
    restore.restore();
  }
};
